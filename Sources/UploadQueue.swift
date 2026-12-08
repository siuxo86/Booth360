import Foundation
import Network
import SwiftUI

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
        monitor.start(queue: DispatchQueue(label: "upload.monitor"))
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.kick() }
        }
        pending = files().count
        kick()
    }

    func add(_ file: URL) {
        let dest = Self.dir.appendingPathComponent(file.lastPathComponent)
        if !FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.copyItem(at: file, to: dest)
        }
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

    private func drain() async {
        for f in files() {
            guard let cfg = configProvider?() else {
                lastError = "Caricamento online non attivo o non configurato"
                return
            }
            do {
                let link = try await upload(f, cfg)
                links[f.lastPathComponent] = link
                lastError = nil
                try? FileManager.default.removeItem(at: f)
                pending = files().count
            } catch {
                lastError = error.localizedDescription
                return   // riprova al prossimo giro (timer o ritorno della rete)
            }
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
    @ObservedObject var settings: BoothSettings
    @Environment(\.dismiss) private var dismiss
    @State private var link: String?
    @State private var error: String?
    @State private var loading = true

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    Text(settings.eventName.isEmpty ? "Magic Party Booth" : settings.eventName)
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
                        ShareLink(item: link) {
                            Label("Condividi il link", systemImage: "link")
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
        let event = settings.eventName.trimmingCharacters(in: .whitespaces)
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
