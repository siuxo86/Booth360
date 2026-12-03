import SwiftUI

enum SpeedOption: String, CaseIterable, Identifiable {
    case normal = "Normale"
    case half = "Slow ½"
    case quarter = "Slow ¼"
    case ramp = "Rampa"

    var id: String { rawValue }

    /// Di quanto si allunga la durata del video (4 = un quarto di velocità)
    var factor: Double {
        switch self {
        case .normal: return 1
        case .half: return 2
        case .quarter, .ramp: return 4
        }
    }

    var isRamp: Bool { self == .ramp }
}

enum OverlayMode: String, CaseIterable, Identifiable, Codable {
    case none = "Nessuno"
    case logo = "Logo in basso"
    case frame = "Cornice intera"

    var id: String { rawValue }
}

enum EffectOption: String, CaseIterable, Identifiable {
    case none = "Nessuno"
    case reverse = "Reverse"
    case boomerang = "Boomerang"

    var id: String { rawValue }
}

enum FilterOption: String, CaseIterable, Identifiable {
    case none = "Nessuno"
    case noir = "Bianco e nero"
    case sepia = "Seppia"
    case vivid = "Vivace"
    case vintage = "Vintage"

    var id: String { rawValue }
}

enum ThemeFileKind {
    case anim, intro, outro

    var base: String {
        switch self {
        case .anim: return "anim"
        case .intro: return "intro"
        case .outro: return "outro"
        }
    }
}

/// Un tema evento: logo/cornice + brani musicali
struct Theme: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var overlayMode: OverlayMode = .logo
    var hasOverlay = false
    var musicFiles: [String] = []
    var animFile: String?
    var introFile: String?
    var outroFile: String?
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
    @Published var useFrontCamera: Bool { didSet { ud.set(useFrontCamera, forKey: "useFrontCamera") } }
    @Published var mirrorVideo: Bool { didSet { ud.set(mirrorVideo, forKey: "mirrorVideo") } }
    @Published var showZoom: Bool { didSet { ud.set(showZoom, forKey: "showZoom") } }
    @Published var effect: EffectOption { didSet { ud.set(effect.rawValue, forKey: "effect") } }
    @Published var filter: FilterOption { didSet { ud.set(filter.rawValue, forKey: "filter") } }
    @Published var useIntro: Bool { didSet { ud.set(useIntro, forKey: "useIntro") } }
    @Published var useOutro: Bool { didSet { ud.set(useOutro, forKey: "useOutro") } }
    @Published var useAnimOverlay: Bool { didSet { ud.set(useAnimOverlay, forKey: "useAnimOverlay") } }
    @Published var backgroundProcessing: Bool { didSet { ud.set(backgroundProcessing, forKey: "backgroundProcessing") } }
    @Published var useLight: Bool { didSet { ud.set(useLight, forKey: "useLight") } }
    @Published var musicStart: Int { didSet { ud.set(musicStart, forKey: "musicStart") } }
    @Published var themes: [Theme] { didSet { saveThemes() } }
    @Published var selectedID: UUID? { didSet { ud.set(selectedID?.uuidString, forKey: "selectedTheme") } }

    private static var docs: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    init() {
        let ud = UserDefaults.standard
        recordSeconds = ud.object(forKey: "recordSeconds") as? Int ?? 10
        countdown = ud.object(forKey: "countdown") as? Int ?? 3
        speed = SpeedOption(rawValue: ud.string(forKey: "speed") ?? "") ?? .ramp
        targetFPS = ud.object(forKey: "targetFPS") as? Int ?? 120
        useFrontCamera = ud.object(forKey: "useFrontCamera") as? Bool ?? true
        mirrorVideo = ud.object(forKey: "mirrorVideo") as? Bool ?? false
        showZoom = ud.object(forKey: "showZoom") as? Bool ?? false
        effect = EffectOption(rawValue: ud.string(forKey: "effect") ?? "") ?? .none
        filter = FilterOption(rawValue: ud.string(forKey: "filter") ?? "") ?? .none
        useIntro = ud.object(forKey: "useIntro") as? Bool ?? false
        useOutro = ud.object(forKey: "useOutro") as? Bool ?? false
        useAnimOverlay = ud.object(forKey: "useAnimOverlay") as? Bool ?? false
        backgroundProcessing = ud.object(forKey: "backgroundProcessing") as? Bool ?? false
        useLight = ud.object(forKey: "useLight") as? Bool ?? false
        musicStart = ud.object(forKey: "musicStart") as? Int ?? 0

        var loaded: [Theme] = []
        if let data = ud.data(forKey: "themes"),
           let decoded = try? JSONDecoder().decode([Theme].self, from: data) {
            loaded = decoded
        }
        if loaded.isEmpty { loaded = [Theme(name: "Evento 1")] }
        themes = loaded

        if let s = ud.string(forKey: "selectedTheme"), let id = UUID(uuidString: s),
           loaded.contains(where: { $0.id == id }) {
            selectedID = id
        } else {
            selectedID = loaded[0].id
        }
        saveThemes()
    }

    // MARK: - Temi

    var current: Theme {
        themes.first(where: { $0.id == selectedID }) ?? themes[0]
    }

    func updateCurrent(_ change: (inout Theme) -> Void) {
        guard let i = themes.firstIndex(where: { $0.id == selectedID }) else { return }
        change(&themes[i])
    }

    func addTheme() {
        let t = Theme(name: "Evento \(themes.count + 1)")
        themes.append(t)
        selectedID = t.id
    }

    func deleteCurrentTheme() {
        guard themes.count > 1, let i = themes.firstIndex(where: { $0.id == selectedID }) else { return }
        try? FileManager.default.removeItem(at: folder(for: themes[i]))
        themes.remove(at: i)
        selectedID = themes[0].id
    }

    private func saveThemes() {
        if let data = try? JSONEncoder().encode(themes) {
            ud.set(data, forKey: "themes")
        }
    }

    private func folder(for theme: Theme) -> URL {
        let url = Self.docs.appendingPathComponent("themes/\(theme.id.uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Logo / cornice

    func overlayImage(for theme: Theme) -> UIImage? {
        guard theme.hasOverlay,
              let data = try? Data(contentsOf: folder(for: theme).appendingPathComponent("overlay.png"))
        else { return nil }
        return UIImage(data: data)
    }

    func setOverlay(data: Data) {
        guard let img = UIImage(data: data)?.normalized(), let png = img.pngData() else { return }
        try? png.write(to: folder(for: current).appendingPathComponent("overlay.png"))
        updateCurrent { $0.hasOverlay = true }
    }

    func removeOverlay() {
        try? FileManager.default.removeItem(at: folder(for: current).appendingPathComponent("overlay.png"))
        updateCurrent { $0.hasOverlay = false }
    }

    // MARK: - Intro / outro / overlay animato

    func fileURL(_ kind: ThemeFileKind, for theme: Theme) -> URL? {
        let name: String?
        switch kind {
        case .anim: name = theme.animFile
        case .intro: name = theme.introFile
        case .outro: name = theme.outroFile
        }
        guard let name else { return nil }
        let url = folder(for: theme).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func setFile(_ kind: ThemeFileKind, from url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        removeFile(kind)
        let name = "\(kind.base).\(url.pathExtension.lowercased())"
        let dest = folder(for: current).appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dest)
        guard (try? FileManager.default.copyItem(at: url, to: dest)) != nil else { return }
        updateCurrent { t in
            switch kind {
            case .anim: t.animFile = name
            case .intro: t.introFile = name
            case .outro: t.outroFile = name
            }
        }
    }

    func removeFile(_ kind: ThemeFileKind) {
        if let u = fileURL(kind, for: current) { try? FileManager.default.removeItem(at: u) }
        updateCurrent { t in
            switch kind {
            case .anim: t.animFile = nil
            case .intro: t.introFile = nil
            case .outro: t.outroFile = nil
            }
        }
    }

    // MARK: - Musica

    func addMusic(urls: [URL]) {
        let dir = folder(for: current)
        var added: [String] = []
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let name = url.lastPathComponent
            let dest = dir.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: dest)
            if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                added.append(name)
            }
        }
        updateCurrent { t in
            for n in added where !t.musicFiles.contains(n) { t.musicFiles.append(n) }
        }
    }

    func removeMusic(_ name: String) {
        try? FileManager.default.removeItem(at: folder(for: current).appendingPathComponent(name))
        updateCurrent { $0.musicFiles.removeAll { $0 == name } }
    }

    func firstMusicURL() -> URL? {
        guard let n = current.musicFiles.first else { return nil }
        return folder(for: current).appendingPathComponent(n)
    }

    /// Prossimo brano del tema, uno dopo l'altro (a rotazione)
    func nextMusicURL() -> URL? {
        let t = current
        guard !t.musicFiles.isEmpty else { return nil }
        let key = "musicIndex-\(t.id.uuidString)"
        let i = ud.integer(forKey: key) % t.musicFiles.count
        ud.set(i + 1, forKey: key)
        return folder(for: t).appendingPathComponent(t.musicFiles[i])
    }
}
