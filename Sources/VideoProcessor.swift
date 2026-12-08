import AVFoundation
import UIKit
import Photos
import CoreImage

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
    var filter: FilterOption = .none
    var effect: EffectOption = .none
    var overlay: UIImage?
    var overlayMode: OverlayMode
    var animatedOverlay: URL?        // GIF / APNG / MOV con trasparenza
    var introURL: URL?
    var introLogo = false            // se true e manca il video, crea un'intro con il logo
    var outroURL: URL?
    var outroLogo = false
    var musicURL: URL?
    var musicStart: Double = 0
    var outputFPS: Int = 60
    var pulse = false
    var flash = false
    var vignette = false
    var glow = false
    var speedStyle: SpeedOption = .normal
    var overlayText: String?         // scritta (nome evento + data) sul video
}

enum VideoProcessor {
    static let videoExts: Set<String> = ["mov", "mp4", "m4v"]

    /// Elabora il video: slow motion + filtro + specchio, poi overlay, poi effetti/intro/outro/musica
    static func process(input: URL,
                        options: ProcessOptions,
                        progress: @escaping (Float) -> Void) async throws -> URL {

        let hasOverlay = options.animatedOverlay != nil || options.overlayText != nil
            || (options.overlay != nil && options.overlayMode != .none)
        let wantsIntro = options.introURL != nil || (options.introLogo && options.overlay != nil)
        let wantsOutro = options.outroURL != nil || (options.outroLogo && options.overlay != nil)
        let needs3 = options.effect == .reverse || options.effect == .boomerang || wantsIntro || wantsOutro || options.musicURL != nil
        let stages = Float(1 + (hasOverlay ? 1 : 0) + (needs3 ? 1 : 0))

        let tmp = FileManager.default.temporaryDirectory
        let id = UUID().uuidString
        var current = input
        var made: [URL] = []
        var index: Float = 0

        let s1 = tmp.appendingPathComponent("b1-\(id).mp4")
        let i1 = index
        try await stage1(input: input, options: options, outURL: s1) { progress((i1 + $0) / stages) }
        current = s1
        made.append(s1)
        index += 1

        if hasOverlay {
            let s2 = tmp.appendingPathComponent("b2-\(id).mp4")
            let i2 = index
            try await stage2(input: current, options: options, outURL: s2) { progress((i2 + $0) / stages) }
            current = s2
            made.append(s2)
            index += 1
        }

        if needs3 {
            let s3 = tmp.appendingPathComponent("b3-\(id).mp4")
            let i3 = index
            try await stage3(main: current, options: options, outURL: s3, tag: id) { progress((i3 + $0) / stages) }
            current = s3
            made.append(s3)
        }

        for u in made where u != current { try? FileManager.default.removeItem(at: u) }
        progress(1)
        return current
    }

    // MARK: - Fase 1: rallentatore, specchio, filtro

    private static func stage1(input: URL, options: ProcessOptions, outURL: URL,
                               progress: @escaping (Float) -> Void) async throws {
        let asset = AVURLAsset(url: input)
        guard let src = try await asset.loadTracks(withMediaType: .video).first else {
            throw ProcessError.noVideoTrack
        }
        let duration = try await asset.load(.duration)
        let transform = try await src.load(.preferredTransform)

        let comp = AVMutableComposition()
        guard let vt = comp.addMutableTrack(withMediaType: .video,
                                            preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ProcessError.noVideoTrack
        }
        let fullRange = CMTimeRange(start: .zero, duration: duration)
        try vt.insertTimeRange(fullRange, of: src, at: .zero)
        vt.preferredTransform = transform

        if options.ramp {
            VideoProcessor.applyRamp(to: comp, duration: duration, peak: options.speedFactor, style: options.speedStyle)
        } else if options.speedFactor != 1 {
            comp.scaleTimeRange(fullRange,
                                toDuration: CMTimeMultiplyByFloat64(duration, multiplier: options.speedFactor))
        }

        // Fermo immagine: a metà il video quasi si blocca per un secondo
        if options.effect == .freeze {
            let half = CMTimeMultiplyByFloat64(comp.duration, multiplier: 0.5)
            let hold = CMTime(seconds: 0.03, preferredTimescale: 600)
            if comp.duration.seconds > 1 {
                comp.scaleTimeRange(CMTimeRange(start: half, duration: hold),
                                    toDuration: CMTime(seconds: 1.0, preferredTimescale: 600))
            }
        }

        let mirror = options.mirror
        let filter = options.filter
        let pulse = options.pulse, flash = options.flash, vignette = options.vignette, glow = options.glow
        let vc = try await AVMutableVideoComposition.videoComposition(with: comp) { request in
            let extent = request.sourceImage.extent
            var image = request.sourceImage
            if mirror {
                image = image.transformed(by: CGAffineTransform(scaleX: -1, y: 1)
                    .translatedBy(x: -extent.width - 2 * extent.minX, y: 0))
            }
            switch filter {
            case .none: break
            case .noir: image = image.applyingFilter("CIPhotoEffectNoir")
            case .sepia: image = image.applyingFilter("CISepiaTone", parameters: [kCIInputIntensityKey: 0.9])
            case .vivid: image = image.applyingFilter("CIColorControls",
                                                      parameters: [kCIInputSaturationKey: 1.5, kCIInputContrastKey: 1.1])
            case .vintage: image = image.applyingFilter("CIPhotoEffectInstant")
            case .neon:
                image = image.applyingFilter("CIColorControls",
                                             parameters: [kCIInputSaturationKey: 1.7, kCIInputContrastKey: 1.15])
                image = image.applyingFilter("CIBloom", parameters: [kCIInputRadiusKey: 10, kCIInputIntensityKey: 0.6])
            case .cinema:
                image = image.applyingFilter("CIColorControls",
                                             parameters: [kCIInputSaturationKey: 0.85, kCIInputContrastKey: 1.15])
                image = image.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 0.9, kCIInputRadiusKey: 1.6])
            case .warm: image = image.applyingFilter("CIPhotoEffectTransfer")
            case .pop:
                image = image.applyingFilter("CIColorControls",
                                             parameters: [kCIInputSaturationKey: 1.9, kCIInputContrastKey: 1.2])
            case .dreamy:
                image = image.applyingFilter("CIBloom", parameters: [kCIInputRadiusKey: 14, kCIInputIntensityKey: 0.8])
            case .comic: image = image.applyingFilter("CIComicEffect")
            case .pixel: image = image.applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: 14])
            case .kaleido:
                image = image.applyingFilter("CIKaleidoscope", parameters: [
                    kCIInputCenterKey: CIVector(x: extent.midX, y: extent.midY), "inputCount": 6])
            case .lens:
                image = image.applyingFilter("CIBumpDistortion", parameters: [
                    kCIInputCenterKey: CIVector(x: extent.midX, y: extent.midY),
                    kCIInputRadiusKey: min(extent.width, extent.height) * 0.6, kCIInputScaleKey: 0.7])
            case .edges: image = image.applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 8])
            }
            let t = request.compositionTime.seconds
            if glow {
                image = image.applyingFilter("CIBloom", parameters: [kCIInputRadiusKey: 10, kCIInputIntensityKey: 0.5])
            }
            if vignette {
                image = image.applyingFilter("CIVignette", parameters: [kCIInputIntensityKey: 1.0, kCIInputRadiusKey: 1.5])
            }
            if t.isFinite && t >= 0 {
                let beat = 0.48   // circa 125 battiti al minuto
                if pulse {
                    let ph = t.truncatingRemainder(dividingBy: beat) / beat
                    let k = max(0, 1 - ph * 2.5)
                    let sc = 1.0 + 0.05 * k * k
                    let cx = extent.midX, cy = extent.midY
                    image = image.transformed(by: CGAffineTransform(translationX: cx, y: cy)
                        .scaledBy(x: sc, y: sc).translatedBy(x: -cx, y: -cy))
                }
                if flash {
                    let ph = t.truncatingRemainder(dividingBy: beat * 2) / (beat * 2)
                    let b = 0.10 * max(0, 1 - ph * 6)
                    if b > 0.001 {
                        image = image.applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: b])
                    }
                }
            }
            request.finish(with: image.cropped(to: extent), context: nil)
        }
        vc.frameDuration = CMTime(value: 1, timescale: CMTimeScale(options.outputFPS))

        try await export(comp, videoComposition: vc, audioMix: nil, to: outURL, progress: progress)
    }

    // MARK: - Fase 2: logo / cornice / overlay animato

    private static func stage2(input: URL, options: ProcessOptions, outURL: URL,
                              progress: @escaping (Float) -> Void) async throws {
        let asset = AVURLAsset(url: input)
        guard let src = try await asset.loadTracks(withMediaType: .video).first else {
            throw ProcessError.noVideoTrack
        }
        let duration = try await asset.load(.duration)
        let transform = try await src.load(.preferredTransform)
        let natural = try await src.load(.naturalSize)

        let comp = AVMutableComposition()
        guard let vt = comp.addMutableTrack(withMediaType: .video,
                                            preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ProcessError.noVideoTrack
        }
        try vt.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: src, at: .zero)

        let rotated = CGRect(origin: .zero, size: natural).applying(transform)
        let renderSize = CGSize(width: abs(rotated.width), height: abs(rotated.height))

        let mainLayer = AVMutableVideoCompositionLayerInstruction(assetTrack: vt)
        mainLayer.setTransform(transform, at: .zero)
        var layers: [AVVideoCompositionLayerInstruction] = [mainLayer]

        // Overlay animato in formato video (MOV/MP4 con trasparenza): seconda traccia sopra al video
        var gif: AnimatedImage?
        if let anim = options.animatedOverlay {
            if videoExts.contains(anim.pathExtension.lowercased()) {
                let oa = AVURLAsset(url: anim)
                if let ot = try await oa.loadTracks(withMediaType: .video).first,
                   let oTrack = comp.addMutableTrack(withMediaType: .video,
                                                     preferredTrackID: kCMPersistentTrackID_Invalid) {
                    let od = try await oa.load(.duration)
                    let osize = try await ot.load(.naturalSize)
                    let otr = try await ot.load(.preferredTransform)
                    if od.seconds > 0.1 {
                        var cursor = CMTime.zero
                        while cursor < duration {
                            let seg = CMTimeMinimum(od, duration - cursor)
                            try oTrack.insertTimeRange(CMTimeRange(start: .zero, duration: seg), of: ot, at: cursor)
                            cursor = cursor + seg
                        }
                        let li = AVMutableVideoCompositionLayerInstruction(assetTrack: oTrack)
                        li.setTransform(fit(otr, natural: osize, into: renderSize, fill: true), at: .zero)
                        layers.insert(li, at: 0)
                    }
                }
            } else {
                gif = AnimatedImage.load(anim)
            }
        }

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = layers

        let vc = AVMutableVideoComposition()
        vc.renderSize = renderSize
        vc.frameDuration = CMTime(value: 1, timescale: CMTimeScale(options.outputFPS))
        vc.instructions = [instruction]

        // Logo / cornice (statici) oppure GIF/APNG animato
        let staticCG = options.overlay?.cgImage
        let overlayCG = gif?.frames.first ?? (options.overlayMode != .none ? staticCG : nil)
        if overlayCG != nil || options.overlayText != nil {
            let parent = CALayer()
            parent.frame = CGRect(origin: .zero, size: renderSize)
            let videoLayer = CALayer()
            videoLayer.frame = parent.frame
            parent.addSublayer(videoLayer)

            let overlayLayer = CALayer()
            if let cg = overlayCG {
                overlayLayer.contents = cg
                let mode: OverlayMode = options.overlayMode == .none ? .frame : options.overlayMode
                if mode == .frame {
                    overlayLayer.frame = parent.frame
                } else {
                    let w = renderSize.width * 0.4
                    let h = w * CGFloat(cg.height) / CGFloat(cg.width)
                    // In questo contesto l'origine (0,0) è in basso a sinistra
                    overlayLayer.frame = CGRect(x: (renderSize.width - w) / 2,
                                                y: renderSize.height * 0.05,
                                                width: w, height: h)
                }
            }
            if let gif, gif.frames.count > 1 {
                let anim = CAKeyframeAnimation(keyPath: "contents")
                anim.values = gif.frames.map { $0 as Any }
                anim.keyTimes = gif.keyTimes
                anim.duration = gif.total
                anim.calculationMode = .discrete
                anim.repeatCount = .infinity
                anim.beginTime = AVCoreAnimationBeginTimeAtZero
                anim.isRemovedOnCompletion = false
                overlayLayer.add(anim, forKey: "gif")
            }
            if overlayCG != nil { parent.addSublayer(overlayLayer) }
            if let text = options.overlayText {
                let tl = CATextLayer()
                tl.string = text
                tl.fontSize = renderSize.width * 0.055
                tl.font = UIFont.boldSystemFont(ofSize: tl.fontSize)
                tl.foregroundColor = UIColor.white.cgColor
                tl.alignmentMode = .center
                tl.isWrapped = true
                tl.contentsScale = 2
                tl.shadowColor = UIColor.black.cgColor
                tl.shadowOpacity = 0.9
                tl.shadowRadius = 6
                tl.shadowOffset = .zero
                tl.frame = CGRect(x: renderSize.width * 0.05, y: renderSize.height * 0.15,
                                  width: renderSize.width * 0.9, height: renderSize.height * 0.12)
                parent.addSublayer(tl)
            }
            vc.animationTool = AVVideoCompositionCoreAnimationTool(
                postProcessingAsVideoLayer: videoLayer, in: parent)
        }

        try await export(comp, videoComposition: vc, audioMix: nil, to: outURL, progress: progress)
    }

    // MARK: - Fase 3: reverse/boomerang, intro, outro, musica

    private static func stage3(main: URL, options: ProcessOptions, outURL: URL, tag: String,
                              progress: @escaping (Float) -> Void) async throws {
        let tmp = FileManager.default.temporaryDirectory
        var extras: [URL] = []
        defer { extras.forEach { try? FileManager.default.removeItem(at: $0) } }

        let mainAsset = AVURLAsset(url: main)
        guard let mainTrack = try await mainAsset.loadTracks(withMediaType: .video).first else {
            throw ProcessError.noVideoTrack
        }
        let mainNatural = try await mainTrack.load(.naturalSize)
        let mainPref = try await mainTrack.load(.preferredTransform)
        let r = CGRect(origin: .zero, size: mainNatural).applying(mainPref)
        let renderSize = CGSize(width: abs(r.width), height: abs(r.height))

        var parts: [URL] = []

        // Intro
        if let u = options.introURL {
            parts.append(u)
        } else if options.introLogo, let logo = options.overlay {
            let u = tmp.appendingPathComponent("intro-\(tag).mp4")
            try await LogoClip.make(logo: logo, size: renderSize, seconds: 2.5, outURL: u)
            extras.append(u)
            parts.append(u)
        }

        // Video principale con eventuale effetto
        switch options.effect {
        case .none, .freeze:
            parts.append(main)
        case .reverse, .boomerang:
            let rev = tmp.appendingPathComponent("rev-\(tag).mp4")
            try await Reverser.reverse(main, to: rev) { progress($0 * 0.6) }
            extras.append(rev)
            if options.effect == .boomerang { parts.append(main) }
            parts.append(rev)
        }

        // Outro
        if let u = options.outroURL {
            parts.append(u)
        } else if options.outroLogo, let logo = options.overlay {
            let u = tmp.appendingPathComponent("outro-\(tag).mp4")
            try await LogoClip.make(logo: logo, size: renderSize, seconds: 2.5, outURL: u)
            extras.append(u)
            parts.append(u)
        }

        // Montaggio
        let comp = AVMutableComposition()
        guard let vt = comp.addMutableTrack(withMediaType: .video,
                                            preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ProcessError.noVideoTrack
        }
        var cursor = CMTime.zero
        var instructions: [AVVideoCompositionInstructionProtocol] = []
        for url in parts {
            let a = AVURLAsset(url: url)
            guard let t = try await a.loadTracks(withMediaType: .video).first else { continue }
            let d = try await a.load(.duration)
            let nat = try await t.load(.naturalSize)
            let pref = try await t.load(.preferredTransform)
            try vt.insertTimeRange(CMTimeRange(start: .zero, duration: d), of: t, at: cursor)
            let li = AVMutableVideoCompositionLayerInstruction(assetTrack: vt)
            li.setTransform(fit(pref, natural: nat, into: renderSize, fill: false), at: cursor)
            let ins = AVMutableVideoCompositionInstruction()
            ins.timeRange = CMTimeRange(start: cursor, duration: d)
            ins.layerInstructions = [li]
            instructions.append(ins)
            cursor = cursor + d
        }
        let total = cursor

        let vc = AVMutableVideoComposition()
        vc.renderSize = renderSize
        vc.frameDuration = CMTime(value: 1, timescale: CMTimeScale(options.outputFPS))
        vc.instructions = instructions

        // Musica sull'intero montaggio, a partire dal punto scelto, ripetuta con dissolvenza finale
        var audioMix: AVMutableAudioMix?
        if let musicURL = options.musicURL {
            let music = AVURLAsset(url: musicURL)
            let md = try await music.load(.duration)
            if let aTrack = try await music.loadTracks(withMediaType: .audio).first,
               let audioTrack = comp.addMutableTrack(withMediaType: .audio,
                                                     preferredTrackID: kCMPersistentTrackID_Invalid),
               md.seconds > 0.1 {
                var start = CMTime(seconds: options.musicStart, preferredTimescale: 600)
                if start.seconds > md.seconds - 1 { start = .zero }
                var at = CMTime.zero
                while at < total {
                    let seg = CMTimeMinimum(md - start, total - at)
                    if seg.seconds < 0.05 { break }
                    try audioTrack.insertTimeRange(CMTimeRange(start: start, duration: seg), of: aTrack, at: at)
                    at = at + seg
                }
                let params = AVMutableAudioMixInputParameters(track: audioTrack)
                let fade = CMTime(seconds: 1, preferredTimescale: 600)
                if total > fade {
                    params.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0,
                                         timeRange: CMTimeRange(start: total - fade, duration: fade))
                }
                let mix = AVMutableAudioMix()
                mix.inputParameters = [params]
                audioMix = mix
            }
        }

        try await export(comp, videoComposition: vc, audioMix: audioMix, to: outURL) {
            progress(0.6 + $0 * 0.4)
        }
    }

    // MARK: - Utilità

    /// Trasformazione che porta un video (con la sua rotazione) dentro un'area di rendering
    private static func fit(_ pref: CGAffineTransform, natural: CGSize, into render: CGSize, fill: Bool) -> CGAffineTransform {
        let r = CGRect(origin: .zero, size: natural).applying(pref)
        let w = abs(r.width), h = abs(r.height)
        var t = pref.concatenating(CGAffineTransform(translationX: -r.minX, y: -r.minY))
        if fill {
            t = t.concatenating(CGAffineTransform(scaleX: render.width / w, y: render.height / h))
        } else {
            let s = min(render.width / w, render.height / h)
            t = t.concatenating(CGAffineTransform(scaleX: s, y: s))
            t = t.concatenating(CGAffineTransform(translationX: (render.width - w * s) / 2,
                                                  y: (render.height - h * s) / 2))
        }
        return t
    }

    private static func export(_ asset: AVAsset,
                               videoComposition: AVVideoComposition?,
                               audioMix: AVAudioMix?,
                               to url: URL,
                               progress: @escaping (Float) -> Void) async throws {
        try? FileManager.default.removeItem(at: url)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw ProcessError.exportFailed("preset non disponibile")
        }
        export.outputURL = url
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
    }
}

extension VideoProcessor {
    /// Rampa di velocità: normale → rallenta gradualmente → resta lento al centro → riaccelera → normale
    static func applyRamp(to comp: AVMutableComposition, duration: CMTime, peak: Double, style: SpeedOption = .ramp) {
        let timescale: CMTimeScale = 600
        let total = Double(Int64((duration.seconds * Double(timescale)).rounded()))
        func tick(_ fraction: Double) -> Int64 { Int64((total * fraction).rounded()) }

        let steps: Double = 4.0
        let span: Double = peak - 1.0
        func down() -> [Double] {
            var r: [Double] = []
            for j in 0..<4 {
                let x: Double = (Double(j) + 0.5) / steps
                r.append(1.0 + span * (1.0 - x))
            }
            return r
        }
        func up() -> [Double] {
            var r: [Double] = []
            for j in 0..<4 {
                let x: Double = (Double(j) + 0.5) / steps
                r.append(1.0 + span * x)
            }
            return r
        }

        // Confini (in frazioni del video originale) e fattore di rallentamento di ogni tratto
        var fractions: [Double]
        var factors: [Double]
        switch style {
        case .slowStart:
            fractions = [0, 0.30, 0.3375, 0.375, 0.4125, 0.45]
            factors = [peak]
            factors.append(contentsOf: down())
        case .slowEnd:
            fractions = [0.55, 0.5875, 0.625, 0.6625, 0.70, 1.0]
            factors = up()
            factors.append(peak)
        default:
            fractions = [0.20, 0.2375, 0.275, 0.3125, 0.35, 0.65, 0.6875, 0.725, 0.7625, 0.80]
            factors = up()
            factors.append(peak)
            factors.append(contentsOf: down())
        }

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
