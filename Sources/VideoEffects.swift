import AVFoundation
import UIKit
import ImageIO

/// Immagine animata (GIF / APNG) letta frame per frame
struct AnimatedImage {
    let frames: [CGImage]
    let keyTimes: [NSNumber]
    let total: Double

    static func load(_ url: URL) -> AnimatedImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let n = CGImageSourceGetCount(src)
        guard n >= 1 else { return nil }
        var frames: [CGImage] = []
        var delays: [Double] = []
        for i in 0..<n {
            guard let cg = CGImageSourceCreateImageAtIndex(src, i, nil) else { continue }
            let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
            var d = 0.1
            if let g = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                d = (g[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (g[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            } else if let p = props?[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
                d = (p[kCGImagePropertyAPNGUnclampedDelayTime] as? Double) ?? (p[kCGImagePropertyAPNGDelayTime] as? Double) ?? 0.1
            }
            if d < 0.02 { d = 0.1 }
            frames.append(cg)
            delays.append(d)
        }
        guard !frames.isEmpty else { return nil }
        let total = delays.reduce(0, +)
        var keyTimes: [NSNumber] = []
        var acc = 0.0
        for d in delays {
            keyTimes.append(NSNumber(value: acc / total))
            acc += d
        }
        return AnimatedImage(frames: frames, keyTimes: keyTimes, total: total)
    }
}

/// Crea una breve clip con il logo animato (dissolvenza + zoom) su fondo nero
enum LogoClip {
    static func make(logo: UIImage, size: CGSize, seconds: Double, outURL: URL) async throws {
        try? FileManager.default.removeItem(at: outURL)
        guard let cg = logo.cgImage else { throw ProcessError.noVideoTrack }
        let w = Int(size.width) & ~1
        let h = Int(size.height) & ~1
        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h
            ])
        writer.add(input)
        guard writer.startWriting() else {
            throw ProcessError.exportFailed(writer.error?.localizedDescription ?? "scrittura non avviata")
        }
        writer.startSession(atSourceTime: .zero)

        let fps = 30
        let total = Int(seconds * Double(fps))
        let ratio = CGFloat(cg.height) / CGFloat(cg.width)
        let baseW = min(CGFloat(w) * 0.7, CGFloat(h) * 0.7 / ratio)

        for i in 0..<total {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            guard let pool = adaptor.pixelBufferPool else { break }
            var pbOpt: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOpt)
            guard let pb = pbOpt else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb),
                                   width: w, height: h, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                   space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.setFillColor(UIColor.black.cgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                let t = Double(i) / Double(fps)
                let fadeIn = min(1, t / 0.6)
                let fadeOut = min(1, (seconds - t) / 0.5)
                let alpha = max(0, min(fadeIn, fadeOut))
                let ease = 1 - pow(1 - min(1, t / 0.9), 3)
                let lw = baseW * CGFloat(0.8 + 0.2 * ease)
                let lh = lw * ratio
                ctx.setAlpha(CGFloat(alpha))
                ctx.draw(cg, in: CGRect(x: (CGFloat(w) - lw) / 2, y: (CGFloat(h) - lh) / 2, width: lw, height: lh))
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: Int64(i), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ProcessError.exportFailed(writer.error?.localizedDescription ?? "clip logo non creata")
        }
    }
}

/// Inverte un video (a blocchi di mezzo secondo, per non riempire la memoria)
enum Reverser {
    static func reverse(_ url: URL, to outURL: URL, progress: @escaping (Float) -> Void) async throws {
        try? FileManager.default.removeItem(at: outURL)
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ProcessError.noVideoTrack
        }
        let duration = try await asset.load(.duration)
        let size = try await track.load(.naturalSize)
        let nominal = try await track.load(.nominalFrameRate)
        let fps = Int32(max(24, min(120, nominal.rounded())))
        let frameDur = CMTime(value: 1, timescale: fps)
        let w = Int(size.width) & ~1
        let h = Int(size.height) & ~1

        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 16_000_000]
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h
            ])
        writer.add(input)
        guard writer.startWriting() else {
            throw ProcessError.exportFailed(writer.error?.localizedDescription ?? "scrittura non avviata")
        }
        writer.startSession(atSourceTime: .zero)

        let totalSeconds = duration.seconds
        let chunk = 0.5
        var end = totalSeconds
        var index = 0
        while end > 0.001 {
            let start = max(0, end - chunk)
            let reader = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                           end: CMTime(seconds: end, preferredTimescale: 600))
            reader.add(out)
            guard reader.startReading() else {
                throw ProcessError.exportFailed(reader.error?.localizedDescription ?? "lettura non avviata")
            }
            var samples: [CMSampleBuffer] = []
            while let sb = out.copyNextSampleBuffer() { samples.append(sb) }
            for sb in samples.reversed() {
                guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
                while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
                adaptor.append(pb, withPresentationTime: CMTimeMultiply(frameDur, multiplier: Int32(index)))
                index += 1
            }
            end = start
            progress(Float(1 - end / totalSeconds))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ProcessError.exportFailed(writer.error?.localizedDescription ?? "inversione non riuscita")
        }
    }
}
