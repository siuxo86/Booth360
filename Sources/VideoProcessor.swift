import AVFoundation
import UIKit
import Photos

enum ProcessError: LocalizedError {
    case noVideoTrack
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "Il video registrato non contiene tracce video."
        case .exportFailed(let m): return "Esportazione non riuscita: \(m)"
        }
    }
}

struct ProcessOptions {
    var speedFactor: Double          // 1 = normale, 2 = metà velocità, 4 = un quarto
    var ramp: Bool = false           // true = rampa: normale, lento al centro, normale
    var mirror: Bool = false
    var overlay: UIImage?
    var overlayMode: OverlayMode
    var musicURL: URL?
    var outputFPS: Int = 60
}

enum VideoProcessor {

    /// Applica slow motion, logo/cornice e musica; restituisce l'MP4 finale
    static func process(input: URL,
                        options: ProcessOptions,
                        progress: @escaping (Float) -> Void) async throws -> URL {

        let asset = AVURLAsset(url: input)
        guard let srcTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ProcessError.noVideoTrack
        }
        let duration = try await asset.load(.duration)
        let transform = try await srcTrack.load(.preferredTransform)
        let natural = try await srcTrack.load(.naturalSize)

        // 1. Composizione con video (e rallentatore)
        let comp = AVMutableComposition()
        guard let videoTrack = comp.addMutableTrack(withMediaType: .video,
                                                    preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ProcessError.noVideoTrack
        }
        let fullRange = CMTimeRange(start: .zero, duration: duration)
        try videoTrack.insertTimeRange(fullRange, of: srcTrack, at: .zero)

        if options.ramp {
            VideoProcessor.applyRamp(to: comp, duration: duration, peak: options.speedFactor)
        } else if options.speedFactor != 1 {
            comp.scaleTimeRange(fullRange,
                                toDuration: CMTimeMultiplyByFloat64(duration, multiplier: options.speedFactor))
        }
        let outDuration = comp.duration

        // 2. Dimensione finale (tiene conto della rotazione verticale)
        let rotated = CGRect(origin: .zero, size: natural).applying(transform)
        let renderSize = CGSize(width: abs(rotated.width), height: abs(rotated.height))

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
        var finalTransform = transform
        if options.mirror {
            finalTransform = transform.concatenating(
                CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: renderSize.width, ty: 0))
        }
        layerInstruction.setTransform(finalTransform, at: .zero)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: outDuration)
        instruction.layerInstructions = [layerInstruction]

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(options.outputFPS))
        videoComposition.instructions = [instruction]

        // 3. Logo o cornice sopra il video
        if options.overlayMode != .none, let cg = options.overlay?.cgImage {
            let parent = CALayer()
            parent.frame = CGRect(origin: .zero, size: renderSize)
            let videoLayer = CALayer()
            videoLayer.frame = parent.frame
            parent.addSublayer(videoLayer)

            let overlayLayer = CALayer()
            overlayLayer.contents = cg
            switch options.overlayMode {
            case .frame:
                overlayLayer.frame = parent.frame
            default:
                let w = renderSize.width * 0.4
                let h = w * CGFloat(cg.height) / CGFloat(cg.width)
                // In questo contesto l'origine (0,0) è in basso a sinistra
                overlayLayer.frame = CGRect(x: (renderSize.width - w) / 2,
                                            y: renderSize.height * 0.05,
                                            width: w, height: h)
            }
            parent.addSublayer(overlayLayer)
            videoComposition.animationTool = AVVideoCompositionCoreAnimationTool(
                postProcessingAsVideoLayer: videoLayer, in: parent)
        }

        // 4. Musica (ripetuta se più corta, con dissolvenza finale)
        var audioMix: AVMutableAudioMix?
        if let musicURL = options.musicURL {
            let music = AVURLAsset(url: musicURL)
            let musicDuration = try await music.load(.duration)
            if let aTrack = try await music.loadTracks(withMediaType: .audio).first,
               let audioTrack = comp.addMutableTrack(withMediaType: .audio,
                                                     preferredTrackID: kCMPersistentTrackID_Invalid),
               musicDuration.seconds > 0.1 {
                var cursor = CMTime.zero
                while cursor < outDuration {
                    let seg = CMTimeMinimum(musicDuration, outDuration - cursor)
                    try audioTrack.insertTimeRange(CMTimeRange(start: .zero, duration: seg),
                                                   of: aTrack, at: cursor)
                    cursor = cursor + seg
                }
                let params = AVMutableAudioMixInputParameters(track: audioTrack)
                let fade = CMTime(seconds: 1, preferredTimescale: 600)
                if outDuration > fade {
                    params.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0,
                                         timeRange: CMTimeRange(start: outDuration - fade, duration: fade))
                }
                let mix = AVMutableAudioMix()
                mix.inputParameters = [params]
                audioMix = mix
            }
        }

        // 5. Esportazione
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("booth-\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: outURL)

        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
            throw ProcessError.exportFailed("preset non disponibile")
        }
        export.outputURL = outURL
        export.outputFileType = .mp4
        export.videoComposition = videoComposition
        export.audioMix = audioMix
        export.shouldOptimizeForNetworkUse = true

        let poller = Task {
            while !Task.isCancelled {
                progress(export.progress)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            export.exportAsynchronously { c.resume() }
        }
        poller.cancel()

        guard export.status == .completed else {
            throw ProcessError.exportFailed(export.error?.localizedDescription ?? "errore sconosciuto")
        }
        progress(1)
        return outURL
    }
}

extension VideoProcessor {
    /// Rampa di velocità: normale → rallenta gradualmente → resta lento al centro → riaccelera → normale
    static func applyRamp(to comp: AVMutableComposition, duration: CMTime, peak: Double) {
        let timescale: CMTimeScale = 600
        let total = Double(Int64((duration.seconds * Double(timescale)).rounded()))
        func tick(_ fraction: Double) -> Int64 { Int64((total * fraction).rounded()) }

        // Confini (in frazioni del video originale) e fattore di rallentamento di ogni tratto
        let fractions: [Double] = [0.20, 0.2375, 0.275, 0.3125, 0.35, 0.65, 0.6875, 0.725, 0.7625, 0.80]
        let steps = 4.0
        var factors: [Double] = []
        for i in 0..<4 { factors.append(1 + (peak - 1) * (Double(i) + 0.5) / steps) }
        factors.append(peak)
        for j in 0..<4 { factors.append(1 + (peak - 1) * (1 - (Double(j) + 0.5) / steps)) }

        // Dal fondo verso l'inizio, così i tratti precedenti restano al loro posto
        for k in (0..<factors.count).reversed() {
            let start = tick(fractions[k])
            let end = tick(fractions[k + 1])
            let length = end - start
            guard length > 0 else { continue }
            let newLength = Int64((Double(length) * factors[k]).rounded())
            comp.scaleTimeRange(
                CMTimeRange(start: CMTime(value: start, timescale: timescale),
                            duration: CMTime(value: length, timescale: timescale)),
                toDuration: CMTime(value: newLength, timescale: timescale))
        }
    }
}

enum PhotoSaver {
    /// Salva il video nella libreria Foto dell'iPhone
    static func save(_ url: URL) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            return true
        } catch {
            return false
        }
    }
}
