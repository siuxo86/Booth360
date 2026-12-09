import Foundation
import Network
import SwiftUI
import UIKit

struct UploadConfig {
    var provider: CloudProvider
    var s3: S3Config?
    var clientID: String
    var secret: String
    var event: String
    var useGallery: Bool
}

enum Gallery {
    static let base = "https://siuxo86.github.io/Booth360/"

    static func link(folder: String, event: String, video: String? = nil) -> String {
        var c = URLComponents(string: base)!
        var items = [URLQueryItem(name: "f", value: folder)]
        if let video { items.append(URLQueryItem(name: "v", value: video)) }
        if !event.isEmpty { items.append(URLQueryItem(name: "n", value: event)) }
        if let t = UserDefaults.standard.string(forKey: "galleryTheme"), t != "nero" {
            items.append(URLQueryItem(name: "t", value: t))
        }
        c.queryItems = items
        return c.url!.absoluteString
    }
}

/// Coda di invio: i video restano sul telefono e vengono caricati appena c'è internet, con nuovi tentativi automatici.
@MainActor
final class UploadQueue: ObservableObject {
    @Published var pending = 0
    @Published var online = true
    @Published var lastError: String?
    @Published var links: [String: String] = [:]   // nome file -> link online

    var configProvider: (() -> UploadConfig?)?

    private var running = false
    private var started = false
    private let monitor = NWPathMonitor()
    private var timer: Timer?

    static var dir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("outbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func files() -> [URL] {
        let list = (try? FileManager.default.contentsOfDirectory(at: Self.dir,
                                                                 includingPropertiesForKeys: [.creationDateKey])) ?? []
        return list.filter { $0.pathExtension.lowercased() == "mp4" }.sorted {
            let a = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return a < b
        }
    }

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                self.online = path.status == .satisfied
                if self.online { self.kick() }
            }
        }
        BackgroundUploader.shared.setHandler { [weak self] r in
            Task { @MainActor in self?.backgroundFinished(r) }
        }
        monitor.start(queue: DispatchQueue(label: "upload.monitor"))
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.kick() }
        }
        pending = files().count
        kick()
    }

    private var origin: [String: String] = [:]   // nome nuovo -> nome originale del file

    private func setLink(_ name: String, _ link: String) {
        links[name] = link
        if let o = origin[name] { links[o] = link }
    }

    private static func niceName(event: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "it_IT")
        f.dateFormat = event.isEmpty ? "yyyy-MM-dd HH\u{2236}mm" : "HH\u{2236}mm"   // se c'è l'evento la data è già nel nome
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        var ev = event.components(separatedBy: bad).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if ev.isEmpty { ev = "Booth" }
        return "\(ev) - \(f.string(from: Date()))"
    }

    func add(_ file: URL) {
        let name = file.lastPathComponent
        let event = (configProvider?()?.event ?? "")
        var base = Self.niceName(event: event)
        var dest = Self.dir.appendingPathComponent(base + ".mp4")
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            base = Self.niceName(event: event) + " (\(n))"; n += 1
            dest = Self.dir.appendingPathComponent(base + ".mp4")
        }
        origin[dest.lastPathComponent] = name
        try? FileManager.default.copyItem(at: file, to: dest)
        pending = files().count
        kick()
    }

    func kick() {
        guard !running else { return }
        guard !files().isEmpty else { pending = 0; return }
        running = true
        Task { @MainActor in
            await drain()
            running = false
        }
    }

    // Stato dei file già consegnati al sistema per l'invio in background
    private static let stateKey = "outbox.state"
    private func state() -> [String: [String: String]] {
        UserDefaults.standard.dictionary(forKey: Self.stateKey) as? [String: [String: String]] ?? [:]
    }
    private func setState(_ s: [String: [String: String]]) {
        UserDefaults.standard.set(s, forKey: Self.stateKey)
    }

    private func backgroundFinished(_ r: BackgroundUploader.Result) {
        var st = state()
        let info = st[r.name]
        st.removeValue(forKey: r.name)
        setState(st)
        if let id = r.fileID, let info {
            let folder = info["folder"] ?? ""
            let event = info["event"] ?? ""
            setLink(r.name, info["gallery"] == "1"
                ? Gallery.link(folder: folder, event: event, video: id)
                : "https://drive.google.com/file/d/\(id)/view")
            lastError = nil
            try? FileManager.default.removeItem(at: Self.dir.appendingPathComponent(r.name))
        } else if let id = r.fileID {
            // esito arrivato senza informazioni salvate: il video è comunque online
            _ = id
            try? FileManager.default.removeItem(at: Self.dir.appendingPathComponent(r.name))
        } else {
            lastError = r.error
        }
        pending = files().count
        kick()
    }

    private func drain() async {
        let active = await BackgroundUploader.shared.activeNames()
        var st = state()
        // pulizia: stato senza un invio attivo -> riparte da capo
        for (name, _) in st where !active.contains(name) {
            st.removeValue(forKey: name)
        }
        setState(st)
        for f in files() {
            if cfgProvider()?.provider == .drive {
                if st[f.lastPathComponent] != nil || active.contains(f.lastPathComponent) { continue }   // già in mano al sistema
                guard let cfg = configProvider?() else { lastError = "Caricamento online non attivo o non configurato"; return }
                guard GoogleDrive.isLinked, !cfg.clientID.isEmpty else {
                    lastError = "Google Drive non collegato"
                    return
                }
                do {
                    let s = try await GoogleDrive.startResumable(file: f, clientID: cfg.clientID,
                                                                 secret: cfg.secret, event: cfg.event)
                    st[f.lastPathComponent] = ["folder": s.folder, "event": cfg.event,
                                               "gallery": cfg.useGallery ? "1" : "0"]
                    setState(st)
                    BackgroundUploader.shared.start(file: f, to: s.url)
                    lastError = nil
                } catch {
                    lastError = error.localizedDescription
                    return
                }
                continue
            }
            await legacyUpload(f)
            if lastError != nil { return }
        }
    }

    private func cfgProvider() -> UploadConfig? { configProvider?() }

    private func legacyUpload(_ f: URL) async {
        guard let cfg = configProvider?() else {
            lastError = "Caricamento online non attivo o non configurato"
            return
        }
        do {
            let link = try await upload(f, cfg)
            setLink(f.lastPathComponent, link)
            lastError = nil
            try? FileManager.default.removeItem(at: f)
            pending = files().count
        } catch {
            lastError = error.localizedDescription   // riprova al prossimo giro (timer o ritorno della rete)
        }
    }

    private func upload(_ file: URL, _ cfg: UploadConfig) async throws -> String {
        switch cfg.provider {
        case .drive:
            guard GoogleDrive.isLinked, !cfg.clientID.isEmpty else {
                throw ProcessError.exportFailed("Google Drive non collegato")
            }
            let up = try await GoogleDrive.upload(file: file, clientID: cfg.clientID, secret: cfg.secret,
                                                  event: cfg.event)
            return cfg.useGallery ? Gallery.link(folder: up.folderID, event: cfg.event, video: up.fileID) : up.viewLink
        case .s3:
            guard let s3 = cfg.s3 else { throw ProcessError.exportFailed("Storage S3 non configurato") }
            let key = "booth/\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8).lowercased()).mp4"
            return try await S3Uploader.upload(file: file, key: key, cfg: s3)
        }
    }
}

/// QR unico dell'evento: crea (se serve) la cartella su Drive e mostra il link della galleria.
struct EventQRView: View {
    @State private var copied = false
    @ObservedObject var settings: BoothSettings
    @Environment(\.dismiss) private var dismiss
    @State private var link: String?
    @State private var error: String?
    @State private var loading = true

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    Text(settings.displayEventName.isEmpty ? "Magic Party Booth" : settings.displayEventName)
                        .font(.title2.bold())
                    if let link, let qr = QRCode.image(from: link) {
                        Image(uiImage: qr)
                            .resizable().interpolation(.none)
                            .frame(width: 280, height: 280)
                            .padding(14).background(Color.white).cornerRadius(12)
                        Text("Scansiona e trova i tuoi video")
                            .font(.headline)
                        Text(link).font(.caption2).foregroundColor(.secondary)
                            .multilineTextAlignment(.center).textSelection(.enabled)
                        ShareLink(item: Image(uiImage: qr),
                                  preview: SharePreview("QR evento", image: Image(uiImage: qr))) {
                            Label("Condividi il QR (stampa, AirDrop, WhatsApp)", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderedProminent)
                        Button {
                            UIPasteboard.general.string = link
                            copied = true
                        } label: {
                            Label(copied ? "Link copiato ✓" : "Copia il link", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        ShareLink(item: link) {
                            Label("Invia il link (WhatsApp…)", systemImage: "link")
                        }
                        .buttonStyle(.bordered)
                    } else if loading {
                        ProgressView("Preparo la galleria…")
                    } else {
                        Text(error ?? "Non riesco a creare la galleria.")
                            .foregroundColor(.red).multilineTextAlignment(.center)
                        Button("Riprova") { Task { await prepare() } }.buttonStyle(.bordered)
                    }
                }
                .padding()
            }
            .navigationTitle("QR dell'evento")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fine") { dismiss() } } }
        }
        .task { await prepare() }
    }

    private func prepare() async {
        loading = true
        error = nil
        let event = settings.fullEventName
        do {
            guard GoogleDrive.isLinked else { throw ProcessError.exportFailed("Collega prima Google Drive") }
            let folder = try await GoogleDrive.eventFolder(clientID: settings.driveClientID.trimmingCharacters(in: .whitespaces),
                                                           secret: settings.driveSecret.trimmingCharacters(in: .whitespaces),
                                                           event: event)
            link = Gallery.link(folder: folder, event: event)
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }
}


/// Elenco degli eventi creati: tocca un evento per rivederne il QR.
struct EventListView: View {
    @State private var events = GoogleDrive.knownEvents()
    @State private var selected: (name: String, folder: String)?

    var body: some View {
        List {
            if events.isEmpty {
                Text("Nessun evento ancora. Crea il primo scrivendo il nome dell'evento e aprendo «Mostra il QR dell'evento».")
                    .foregroundColor(.secondary)
            }
            ForEach(events, id: \.folder) { e in
                Button(e.name.isEmpty ? "Magic Party Booth" : e.name) { selected = e }
            }
        }
        .navigationTitle("Eventi creati")
        .sheet(isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
            if let e = selected { SavedEventQR(name: e.name, folder: e.folder) }
        }
    }
}

struct SavedEventQR: View {
    let name: String
    let folder: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let link = Gallery.link(folder: folder, event: name)
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    Text(name.isEmpty ? "Magic Party Booth" : name).font(.title2.bold())
                    if let qr = QRCode.image(from: link) {
                        Image(uiImage: qr).resizable().interpolation(.none)
                            .frame(width: 280, height: 280)
                            .padding(14).background(Color.white).cornerRadius(12)
                        Text("Scansiona e trova i tuoi video").font(.headline)
                        Text(link).font(.caption2).foregroundColor(.secondary)
                            .multilineTextAlignment(.center).textSelection(.enabled)
                        ShareLink(item: Image(uiImage: qr),
                                  preview: SharePreview("QR evento", image: Image(uiImage: qr))) {
                            Label("Condividi il QR (stampa, AirDrop, WhatsApp)", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderedProminent)
                        ShareLink(item: link) { Label("Condividi il link", systemImage: "link") }
                            .buttonStyle(.bordered)
                    }
                }
                .padding()
            }
            .navigationTitle("QR dell'evento")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fine") { dismiss() } } }
        }
    }
}


/// Invio in background gestito dal sistema: continua anche con l'app chiusa (non con l'app "forzata a chiudere" dal selettore app)
final class BackgroundUploader: NSObject, URLSessionDataDelegate {
    static let shared = BackgroundUploader()
    static let identifier = "com.booth360.upload"

    typealias Result = (name: String, fileID: String?, error: String?)

    private var session: URLSession!
    private let lock = DispatchQueue(label: "bgupload.lock")
    private var buffers: [Int: Data] = [:]
    private var waiting: [Result] = []
    private var handler: ((Result) -> Void)?
    var completionHandler: (() -> Void)?

    override init() {
        super.init()
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        cfg.waitsForConnectivity = true
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }

    /// Imposta chi riceve gli esiti; quelli arrivati prima vengono consegnati subito
    func setHandler(_ h: @escaping (Result) -> Void) {
        lock.sync {
            handler = h
            let early = waiting
            waiting = []
            for r in early { h(r) }
        }
    }

    func start(file: URL, to url: URL) {
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
        let task = session.uploadTask(with: req, fromFile: file)
        task.taskDescription = file.lastPathComponent
        task.resume()
    }

    /// Nomi dei file che il sistema sta ancora inviando
    func activeNames() async -> Set<String> {
        await withCheckedContinuation { cont in
            session.getAllTasks { tasks in
                cont.resume(returning: Set(tasks.compactMap { $0.taskDescription }))
            }
        }
    }

    private func deliver(_ r: Result) {
        lock.sync {
            if let handler { handler(r) } else { waiting.append(r) }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.sync { buffers[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let name = task.taskDescription ?? ""
        let data = lock.sync { buffers.removeValue(forKey: task.taskIdentifier) } ?? Data()
        if let error {
            if (error as NSError).code == NSURLErrorCancelled { return }
            deliver((name, nil, error.localizedDescription))
            return
        }
        let code = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        let id = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["id"] as? String
        if (200..<300).contains(code), let id {
            deliver((name, id, nil))
        } else {
            deliver((name, nil, "Google ha risposto \(code)"))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.completionHandler?()
            self.completionHandler = nil
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        BackgroundUploader.shared.completionHandler = completionHandler
    }
}
