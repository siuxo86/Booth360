import SwiftUI

enum SpeedOption: String, CaseIterable, Identifiable {
    case normal = "Normale"
    case half = "Slow ½"
    case quarter = "Slow ¼"

    var id: String { rawValue }

    /// Di quanto si allunga la durata del video (2 = metà velocità)
    var factor: Double {
        switch self {
        case .normal: return 1
        case .half: return 2
        case .quarter: return 4
        }
    }
}

enum OverlayMode: String, CaseIterable, Identifiable {
    case none = "Nessuno"
    case logo = "Logo in basso"
    case frame = "Cornice intera"

    var id: String { rawValue }
}

extension UIImage {
    /// Raddrizza l'orientamento, così il logo non esce ruotato nel video
    func normalized() -> UIImage {
        if imageOrientation == .up { return self }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

/// Impostazioni dell'evento, salvate sul telefono
final class BoothSettings: ObservableObject {
    private let ud = UserDefaults.standard

    @Published var recordSeconds: Int { didSet { ud.set(recordSeconds, forKey: "recordSeconds") } }
    @Published var countdown: Int { didSet { ud.set(countdown, forKey: "countdown") } }
    @Published var speed: SpeedOption { didSet { ud.set(speed.rawValue, forKey: "speed") } }
    @Published var targetFPS: Int { didSet { ud.set(targetFPS, forKey: "targetFPS") } }
    @Published var overlayMode: OverlayMode { didSet { ud.set(overlayMode.rawValue, forKey: "overlayMode") } }
    @Published var overlayImage: UIImage?
    @Published var musicURL: URL?
    @Published var musicName: String?

    private var docs: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    init() {
        let ud = UserDefaults.standard
        recordSeconds = ud.object(forKey: "recordSeconds") as? Int ?? 10
        countdown = ud.object(forKey: "countdown") as? Int ?? 3
        speed = SpeedOption(rawValue: ud.string(forKey: "speed") ?? "") ?? .half
        targetFPS = ud.object(forKey: "targetFPS") as? Int ?? 120
        overlayMode = OverlayMode(rawValue: ud.string(forKey: "overlayMode") ?? "") ?? .logo

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if let data = try? Data(contentsOf: docs.appendingPathComponent("overlay.png")) {
            overlayImage = UIImage(data: data)
        }
        if let file = ud.string(forKey: "musicFile") {
            let url = docs.appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: url.path) {
                musicURL = url
                musicName = ud.string(forKey: "musicName")
            }
        }
    }

    func setOverlay(data: Data) {
        guard let img = UIImage(data: data)?.normalized() else { return }
        overlayImage = img
        try? img.pngData()?.write(to: docs.appendingPathComponent("overlay.png"))
    }

    func removeOverlay() {
        overlayImage = nil
        try? FileManager.default.removeItem(at: docs.appendingPathComponent("overlay.png"))
    }

    func setMusic(from url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }

        removeMusic()
        let ext = url.pathExtension.isEmpty ? "m4a" : url.pathExtension
        let dest = docs.appendingPathComponent("music.\(ext)")
        do {
            try FileManager.default.copyItem(at: url, to: dest)
        } catch {
            return
        }
        musicURL = dest
        musicName = url.lastPathComponent
        ud.set(dest.lastPathComponent, forKey: "musicFile")
        ud.set(url.lastPathComponent, forKey: "musicName")
    }

    func removeMusic() {
        if let u = musicURL { try? FileManager.default.removeItem(at: u) }
        musicURL = nil
        musicName = nil
        ud.removeObject(forKey: "musicFile")
        ud.removeObject(forKey: "musicName")
    }
}
