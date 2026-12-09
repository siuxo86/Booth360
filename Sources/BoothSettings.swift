import SwiftUI

enum SpeedOption: String, CaseIterable, Identifiable {
    case normal = "Normale"
    case half = "Slow ½"
    case quarter = "Slow ¼"
    case ramp = "Rampa"
    case fast = "Veloce ×2"
    case slowStart = "Lento all'inizio"
    case slowEnd = "Lento alla fine"

    var id: String { rawValue }

    /// Di quanto si allunga la durata del video (4 = un quarto di velocità)
    var factor: Double {
        switch self {
        case .normal: return 1
        case .half: return 2
        case .quarter, .ramp, .slowStart, .slowEnd: return 4
        case .fast: return 0.5
        }
    }

    var isRamp: Bool { self == .ramp || self == .slowStart || self == .slowEnd }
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
    case freeze = "Fermo immagine"

    var id: String { rawValue }
}

enum FilterOption: String, CaseIterable, Identifiable {
    case none = "Nessuno"
    case noir = "Bianco e nero"
    case sepia = "Seppia"
    case vivid = "Vivace"
    case vintage = "Vintage"
    case neon = "Neon"
    case cinema = "Cinema"
    case warm = "Caldo"
    case pop = "Pop"
    case dreamy = "Sogno"
    case comic = "Fumetto"
    case pixel = "Pixel"
    case kaleido = "Caleidoscopio"
    case lens = "Lente"
    case edges = "Contorni neon"

    var id: String { rawValue }
}

enum CloudProvider: String, CaseIterable, Identifiable {
    case drive = "Google Drive"
    case s3 = "Storage S3"

    var id: String { rawValue }
}

enum EndStyle: String, CaseIterable, Identifiable {
    case nero = "Nero e oro"
    case oro = "Oro e festa"
    case verde = "Verde semplice"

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
    @Published var cloudEnabled: Bool { didSet { ud.set(cloudEnabled, forKey: "cloudEnabled") } }
    @Published var cloudProvider: CloudProvider { didSet { ud.set(cloudProvider.rawValue, forKey: "cloudProvider") } }
    @Published var showAlerts: Bool { didSet { ud.set(showAlerts, forKey: "showAlerts") } }
    @Published var endStyle: EndStyle { didSet { ud.set(endStyle.rawValue, forKey: "endStyle") } }
    @Published var galleryTheme: String { didSet { ud.set(galleryTheme, forKey: "galleryTheme") } }
    @Published var endSound: Bool { didSet { ud.set(endSound, forKey: "endSound") } }
    @Published var startAlert: String { didSet { ud.set(startAlert, forKey: "startAlert") } }
    @Published var endAlert: String { didSet { ud.set(endAlert, forKey: "endAlert") } }
    @Published var eventName: String { didSet { ud.set(eventName, forKey: "eventName") } }
    @Published var eventDate: Date {
        didSet { ud.set(eventDate, forKey: "eventDate"); ud.set(Date(), forKey: "eventDateSetAt") }
    }
    /// Nome completo dell'evento: "Nome - gg-mm-aaaa" (vuoto se il nome non c'è)
    var fullEventName: String {
        let n = eventName.trimmingCharacters(in: .whitespaces)
        if n.isEmpty { return "" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "it_IT")
        f.dateFormat = "dd\u{2215}MM\u{2215}yyyy"   // barra "∕" (simile a /, ammessa nei nomi di file e cartelle)
        return "\(n) - \(f.string(from: eventDate))"
    }
    /// Come si legge a schermo e sul video: "Nome - gg/mm/aaaa" (internamente il nome resta con i trattini, per cartella e file)
    var displayEventName: String {
        let n = eventName.trimmingCharacters(in: .whitespaces)
        if n.isEmpty { return "" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "it_IT")
        f.dateFormat = "dd/MM/yyyy"
        return "\(n) - \(f.string(from: eventDate))"
    }
    @Published var useGallery: Bool { didSet { ud.set(useGallery, forKey: "useGallery") } }
    @Published var driveClientID: String { didSet { ud.set(driveClientID, forKey: "driveClientID") } }
    @Published var driveSecret: String { didSet { ud.set(driveSecret, forKey: "driveSecret") } }
    @Published var s3Endpoint: String { didSet { ud.set(s3Endpoint, forKey: "s3Endpoint") } }
    @Published var s3Region: String { didSet { ud.set(s3Region, forKey: "s3Region") } }
    @Published var s3Bucket: String { didSet { ud.set(s3Bucket, forKey: "s3Bucket") } }
    @Published var s3Access: String { didSet { ud.set(s3Access, forKey: "s3Access") } }
    @Published var s3Secret: String { didSet { ud.set(s3Secret, forKey: "s3Secret") } }
    @Published var s3PublicBase: String { didSet { ud.set(s3PublicBase, forKey: "s3PublicBase") } }
    @Published var volumeStart: Bool { didSet { ud.set(volumeStart, forKey: "volumeStart") } }
    @Published var showStartButton: Bool { didSet { ud.set(showStartButton, forKey: "showStartButton") } }
    @Published var fxPulse: Bool { didSet { ud.set(fxPulse, forKey: "fxPulse") } }
    @Published var fxFlash: Bool { didSet { ud.set(fxFlash, forKey: "fxFlash") } }
    @Published var fxVignette: Bool { didSet { ud.set(fxVignette, forKey: "fxVignette") } }
    @Published var fxGlow: Bool { didSet { ud.set(fxGlow, forKey: "fxGlow") } }
    @Published var fxText: Bool { didSet { ud.set(fxText, forKey: "fxText") } }
    @Published var useBuiltInMusic: Bool { didSet { ud.set(useBuiltInMusic, forKey: "useBuiltInMusic") } }
    @Published var keepOriginals: Bool { didSet { ud.set(keepOriginals, forKey: "keepOriginals2") } }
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
        cloudEnabled = ud.object(forKey: "cloudEnabled") as? Bool ?? false
        cloudProvider = CloudProvider(rawValue: ud.string(forKey: "cloudProvider") ?? "") ?? .drive
        showAlerts = ud.object(forKey: "showAlerts") as? Bool ?? true
        endStyle = EndStyle(rawValue: ud.string(forKey: "endStyle") ?? "") ?? .nero
        galleryTheme = ud.string(forKey: "galleryTheme") ?? "nero"
        endSound = ud.object(forKey: "endSound") as? Bool ?? true
        startAlert = ud.string(forKey: "startAlert") ?? "Preparati! Si parte"
        endAlert = ud.string(forKey: "endAlert") ?? "Fine! Puoi scendere 🎉"
        eventName = ud.string(forKey: "eventName") ?? ""
        // la data dell'evento è oggi, a meno che sia stata scelta di recente (serata che passa la mezzanotte)
        if let d = ud.object(forKey: "eventDate") as? Date,
           let at = ud.object(forKey: "eventDateSetAt") as? Date,
           Date().timeIntervalSince(at) < 18 * 3600 {
            eventDate = d
        } else {
            eventDate = Date()
        }
        useGallery = ud.object(forKey: "useGallery") as? Bool ?? true
        driveClientID = ud.string(forKey: "driveClientID") ?? ""
        driveSecret = ud.string(forKey: "driveSecret") ?? ""
        s3Endpoint = ud.string(forKey: "s3Endpoint") ?? ""
        s3Region = ud.string(forKey: "s3Region") ?? ""
        s3Bucket = ud.string(forKey: "s3Bucket") ?? ""
        s3Access = ud.string(forKey: "s3Access") ?? ""
        s3Secret = ud.string(forKey: "s3Secret") ?? ""
        s3PublicBase = ud.string(forKey: "s3PublicBase") ?? ""
        volumeStart = ud.object(forKey: "volumeStart") as? Bool ?? false
        showStartButton = ud.object(forKey: "showStartButton") as? Bool ?? true
        fxPulse = ud.object(forKey: "fxPulse") as? Bool ?? false
        fxFlash = ud.object(forKey: "fxFlash") as? Bool ?? false
        fxVignette = ud.object(forKey: "fxVignette") as? Bool ?? false
        fxGlow = ud.object(forKey: "fxGlow") as? Bool ?? false
        fxText = ud.object(forKey: "fxText") as? Bool ?? false
        useBuiltInMusic = ud.object(forKey: "useBuiltInMusic") as? Bool ?? true
        keepOriginals = ud.object(forKey: "keepOriginals2") as? Bool ?? false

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

    // MARK: - Cloud

    var s3Config: S3Config? {
        guard !s3Endpoint.isEmpty, !s3Bucket.isEmpty, !s3Access.isEmpty,
              !s3Secret.isEmpty, !s3PublicBase.isEmpty else { return nil }
        return S3Config(endpoint: s3Endpoint, region: s3Region.isEmpty ? "auto" : s3Region,
                        bucket: s3Bucket, accessKey: s3Access, secretKey: s3Secret,
                        publicBase: s3PublicBase)
    }

    // MARK: - Backup e ripristino dei temi

    func exportBackup() throws -> URL {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("Booth360-backup.b360")
        try? FileManager.default.removeItem(at: out)
        FileManager.default.createFile(atPath: out.path, contents: nil)

        var entries: [(path: String, url: URL, size: UInt64)] = []
        for t in themes {
            let dir = folder(for: t)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for n in names {
                let u = dir.appendingPathComponent(n)
                let size = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? UInt64) ?? 0
                entries.append(("\(t.id.uuidString)/\(n)", u, size))
            }
        }
        let manifest = BackupManifest(themes: themes, selectedID: selectedID,
                                      files: entries.map { BackupFile(path: $0.path, size: $0.size) })
        let json = try JSONEncoder().encode(manifest)

        let handle = try FileHandle(forWritingTo: out)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data("B360BK01".utf8))
        var len = UInt64(json.count).littleEndian
        try handle.write(contentsOf: Data(bytes: &len, count: 8))
        try handle.write(contentsOf: json)
        for e in entries {
            let r = try FileHandle(forReadingFrom: e.url)
            defer { try? r.close() }
            while let chunk = try r.read(upToCount: 1 << 20), !chunk.isEmpty {
                try handle.write(contentsOf: chunk)
            }
        }
        return out
    }

    func restoreBackup(from url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let magic = try handle.read(upToCount: 8), String(data: magic, encoding: .utf8) == "B360BK01",
              let lenData = try handle.read(upToCount: 8), lenData.count == 8 else {
            throw ProcessError.exportFailed("file di backup non valido")
        }
        let len = lenData.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
        guard let json = try handle.read(upToCount: Int(len)),
              let manifest = try? JSONDecoder().decode(BackupManifest.self, from: json),
              !manifest.themes.isEmpty else {
            throw ProcessError.exportFailed("file di backup non valido")
        }
        let root = Self.docs.appendingPathComponent("themes", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for f in manifest.files {
            let dest = root.appendingPathComponent(f.path)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: dest.path, contents: nil)
            let w = try FileHandle(forWritingTo: dest)
            var left = f.size
            while left > 0 {
                guard let chunk = try handle.read(upToCount: Int(min(left, 1 << 20))), !chunk.isEmpty else { break }
                try w.write(contentsOf: chunk)
                left -= UInt64(chunk.count)
            }
            try? w.close()
        }
        themes = manifest.themes
        selectedID = manifest.selectedID ?? manifest.themes[0].id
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

    /// Brani da ballo inclusi nell'app (Pixabay, licenza libera)
    static var builtInTracks: [URL] {
        (Bundle.main.urls(forResourcesWithExtension: "mp3", subdirectory: nil) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("Dance ") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Prossimo brano: se la playlist integrata è attiva, uno a caso (mai lo stesso due volte di fila),
    /// scegliendo tra i brani integrati e quelli del tema; altrimenti i brani del tema a rotazione.
    func nextMusicURL() -> URL? {
        let t = current
        let own = t.musicFiles.map { folder(for: t).appendingPathComponent($0) }
        if useBuiltInMusic {
            let pool = Self.builtInTracks + own
            if !pool.isEmpty {
                let last = ud.string(forKey: "lastMusicName")
                let candidates = pool.count > 1 ? pool.filter { $0.lastPathComponent != last } : pool
                let pick = candidates.randomElement() ?? pool[0]
                ud.set(pick.lastPathComponent, forKey: "lastMusicName")
                return pick
            }
        }
        guard !own.isEmpty else { return nil }
        let key = "musicIndex-\(t.id.uuidString)"
        let i = ud.integer(forKey: key) % own.count
        ud.set(i + 1, forKey: key)
        return own[i]
    }
}
