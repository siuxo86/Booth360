import SwiftUI
import AVFoundation
import MediaPlayer
import CryptoKit

// MARK: - Upload su storage S3 compatibile (Backblaze B2, Cloudflare R2, AWS S3...)

struct S3Config {
    var endpoint: String      // es. s3.eu-central-003.backblazeb2.com
    var region: String        // es. eu-central-003  (R2: auto)
    var bucket: String
    var accessKey: String
    var secretKey: String
    var publicBase: String    // es. https://f003.backblazeb2.com/file/mio-bucket
}

enum S3Uploader {
    private static func hex(_ d: some Sequence<UInt8>) -> String {
        d.map { String(format: "%02x", $0) }.joined()
    }

    private static func hmac(_ key: Data, _ message: String) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key))
        return Data(mac)
    }

    private static func fileHash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hex(hasher.finalize())
    }

    static func upload(file: URL, key: String, cfg: S3Config) async throws -> String {
        var host = cfg.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        host = host.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
        while host.hasSuffix("/") { host.removeLast() }
        let path = "/\(cfg.bucket.trimmingCharacters(in: .whitespacesAndNewlines))/\(key)"

        let utc = TimeZone(identifier: "UTC")
        let f1 = DateFormatter()
        f1.locale = Locale(identifier: "en_US_POSIX"); f1.timeZone = utc
        f1.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let f2 = DateFormatter()
        f2.locale = Locale(identifier: "en_US_POSIX"); f2.timeZone = utc
        f2.dateFormat = "yyyyMMdd"
        let now = Date()
        let amzDate = f1.string(from: now)
        let dateStamp = f2.string(from: now)

        let payloadHash = try fileHash(file)
        let signedHeaders = "content-type;host;x-amz-content-sha256;x-amz-date"
        let canonicalHeaders = "content-type:video/mp4\nhost:\(host)\nx-amz-content-sha256:\(payloadHash)\nx-amz-date:\(amzDate)\n"
        let canonicalRequest = "PUT\n\(path)\n\n\(canonicalHeaders)\n\(signedHeaders)\n\(payloadHash)"
        let scope = "\(dateStamp)/\(cfg.region)/s3/aws4_request"
        let stringToSign = "AWS4-HMAC-SHA256\n\(amzDate)\n\(scope)\n" + hex(SHA256.hash(data: Data(canonicalRequest.utf8)))

        let kDate = hmac(Data(("AWS4" + cfg.secretKey).utf8), dateStamp)
        let kRegion = hmac(kDate, cfg.region)
        let kService = hmac(kRegion, "s3")
        let kSigning = hmac(kService, "aws4_request")
        let signature = hex(hmac(kSigning, stringToSign))

        guard let url = URL(string: "https://\(host)\(path)") else {
            throw ProcessError.exportFailed("indirizzo del cloud non valido")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.timeoutInterval = 900
        req.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
        req.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")
        req.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        req.setValue("AWS4-HMAC-SHA256 Credential=\(cfg.accessKey)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)",
                     forHTTPHeaderField: "Authorization")

        let (data, resp) = try await URLSession.shared.upload(for: req, fromFile: file)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(data: data, encoding: .utf8)?.prefix(160) ?? ""
            throw ProcessError.exportFailed("cloud ha risposto \(code) \(body)")
        }
        var base = cfg.publicBase.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        return base + "/" + key
    }
}

// MARK: - Avvio con tasti volume / telecomando Bluetooth

final class VolumeWatcher: NSObject, ObservableObject {
    let volumeView = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 1, height: 1))
    var onPress: (() -> Void)?
    private var observation: NSKeyValueObservation?
    private let target: Float = 0.5
    /// Diventa vero solo quando siamo certi che il volume è stato davvero portato al valore neutro:
    /// finché non lo è, ignoriamo le variazioni per non perdere la prima pressione dell'utente
    /// né, all'opposto, scambiarla per "rumore" se il volume era già vicino al 50% per altri motivi.
    private var isPrimed = false
    private var primeAttempts = 0

    func start() {
        stop()
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.ambient, options: [.mixWithOthers])
        try? session.setActive(true)
        isPrimed = false
        primeAttempts = 0
        tryPrime()
        observation = session.observe(\.outputVolume, options: [.new]) { [weak self] s, _ in
            guard let self, self.isPrimed else { return }
            if abs(s.outputVolume - self.target) < 0.02 { return }
            DispatchQueue.main.async {
                self.setVolume(self.target)
                self.onPress?()
            }
        }
    }

    func stop() {
        observation?.invalidate()
        observation = nil
        isPrimed = false
    }

    /// Porta il volume al valore neutro e verifica che sia riuscito davvero, riprovando se
    /// il controllo di sistema non era ancora pronto (può succedere nell'istante in cui l'app appare).
    private func tryPrime() {
        primeAttempts += 1
        let session = AVAudioSession.sharedInstance()
        let found = setVolume(target)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            if found, abs(session.outputVolume - self.target) < 0.05 {
                self.isPrimed = true   // confermato: da qui in poi una variazione è una vera pressione
            } else if self.primeAttempts < 16 {
                self.tryPrime()        // riprova per qualche secondo
            } else {
                self.isPrimed = true   // non blocchiamo l'avvio all'infinito: procedo comunque
            }
        }
    }

    @discardableResult
    private func setVolume(_ v: Float) -> Bool {
        guard let slider = volumeView.subviews.first(where: { $0 is UISlider }) as? UISlider else { return false }
        slider.value = v
        return true
    }
}

struct VolumeHost: UIViewRepresentable {
    let view: MPVolumeView
    func makeUIView(context: Context) -> MPVolumeView {
        view.alpha = 0.01
        return view
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

// MARK: - Spazio libero

enum FreeSpace {
    static func gb() -> Double? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        guard let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = v.volumeAvailableCapacityForImportantUsage else { return nil }
        return Double(bytes) / 1_000_000_000
    }
}

// MARK: - Riprese originali non ancora elaborate

enum RawStore {
    static var dir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("raw", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func pending() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "mov" }
    }
}

// MARK: - Backup dei temi

struct BackupFile: Codable {
    var path: String
    var size: UInt64
}

struct BackupManifest: Codable {
    var themes: [Theme]
    var selectedID: UUID?
    var files: [BackupFile]
}
