import SwiftUI
import AVKit

enum Phase {
    case idle
    case countdown(Int)
    case recording
    case processing
    case result(URL)
}

struct ContentView: View {
    @StateObject private var settings = BoothSettings()
    @StateObject private var camera = CameraService()
    @StateObject private var server = LocalVideoServer()

    @State private var phase: Phase = .idle
    @State private var remaining = 0
    @State private var progress: Float = 0
    @State private var showSettings = false
    @State private var errorMessage: String?
    @State private var savedToPhotos = false
    @State private var zoom = 1.0
    @State private var queued = 0
    @State private var lastResult: URL?
    @State private var lastSaved = false
    @State private var chain: Task<Void, Never>?
    @State private var lightOn = false
    @State private var savedBrightness: CGFloat?
    @StateObject private var volume = VolumeWatcher()
    @State private var cloudLinks: [URL: String] = [:]
    @State private var uploadState: [URL: String] = [:]
    @State private var pendingRaw: [URL] = []
    @State private var freeGB: Double?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if case .result(let url) = phase {
                ResultView(url: url,
                           qrURL: cloudLinks[url] ?? server.urlString,
                           online: cloudLinks[url] != nil,
                           status: uploadState[url],
                           saved: savedToPhotos,
                           onRetry: { uploadToCloud(url) }) {
                    phase = .idle
                }
            } else {
                CameraPreview(session: camera.session).ignoresSafeArea()
                if lightOn && settings.useFrontCamera {
                    Rectangle()
                        .strokeBorder(Color.white, lineWidth: 80)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                overlayUI
                VolumeHost(view: volume.volumeView)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                if settings.volumeStart, case .idle = phase {
                    Button("") { startBooth() }
                        .keyboardShortcut(.space, modifiers: [])
                        .frame(width: 0, height: 0)
                        .opacity(0)
                }
            }
        }
        .onAppear {
            pendingRaw = RawStore.pending()
            freeGB = FreeSpace.gb()
            volume.onPress = {
                if case .idle = phase, !showSettings, settings.volumeStart { startBooth() }
            }
            if settings.volumeStart { volume.start() }
            camera.requestAndConfigure(targetFPS: settings.targetFPS, front: settings.useFrontCamera)
            server.start()
            UIApplication.shared.isIdleTimerDisabled = true   // schermo sempre acceso durante l'evento
        }
        .onChange(of: settings.targetFPS) { camera.setTargetFPS($0) }
        .onChange(of: settings.useFrontCamera) { front in
            zoom = 1
            camera.requestAndConfigure(targetFPS: settings.targetFPS, front: front)
        }
        .onChange(of: zoom) { camera.setZoom($0) }
        .onChange(of: settings.volumeStart) { on in
            if on { volume.start() } else { volume.stop() }
        }
        .sheet(isPresented: $showSettings) { SettingsView(settings: settings) }
        .alert("Errore", isPresented: Binding(get: { errorMessage != nil },
                                              set: { if !$0 { errorMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Interfaccia sopra l'anteprima

    @ViewBuilder
    private var overlayUI: some View {
        switch phase {
        case .idle:
            VStack {
                HStack {
                    Text(camera.activeFPS > 0 ? "\(camera.activeFPS) fps" : "…")
                        .font(.caption.bold())
                        .padding(8)
                        .background(.ultraThinMaterial, in: Capsule())
                    if let gb = freeGB, gb < 5 {
                        Text(String(format: "%.1f GB liberi", gb))
                            .font(.caption.bold())
                            .padding(8)
                            .background(Color.red.opacity(0.8), in: Capsule())
                    }
                    Spacer()
                    Menu {
                        ForEach(settings.themes) { t in
                            Button(t.name) { settings.selectedID = t.id }
                        }
                    } label: {
                        Label(settings.current.name, systemImage: "sparkles")
                            .font(.caption.bold())
                            .padding(8)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    Spacer()
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.title2)
                            .padding(10)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
                .padding()

                if let err = camera.errorText {
                    Text(err).padding().background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                Spacer()
                if !pendingRaw.isEmpty {
                    Button {
                        recoverPending()
                    } label: {
                        Label("Recupera \(pendingRaw.count) riprese non elaborate", systemImage: "arrow.clockwise.circle.fill")
                            .font(.subheadline.bold())
                            .padding(10)
                            .background(Color.orange.opacity(0.85), in: Capsule())
                    }
                }
                if queued > 0 {
                    Text("Elaborazione in corso… (\(queued))")
                        .font(.caption.bold())
                        .padding(8)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                if let url = lastResult {
                    Button {
                        savedToPhotos = lastSaved
                        lastResult = nil
                        phase = .result(url)
                    } label: {
                        Label("Ultimo video pronto", systemImage: "play.circle.fill")
                            .font(.subheadline.bold())
                            .padding(10)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
                if settings.showZoom {
                    HStack {
                        Image(systemName: "minus.magnifyingglass")
                        Slider(value: $zoom, in: 1...4)
                        Image(systemName: "plus.magnifyingglass")
                    }
                    .padding(.horizontal, 40)
                }
                Button(action: startBooth) {
                    ZStack {
                        Circle().stroke(Color.white, lineWidth: 4).frame(width: 90, height: 90)
                        Circle().fill(Color.red).frame(width: 72, height: 72)
                    }
                }
                .padding(.bottom, 40)
            }

        case .countdown(let n):
            Text("\(n)")
                .font(.system(size: 220, weight: .heavy))
                .foregroundColor(.white)
                .shadow(radius: 10)

        case .recording:
            VStack {
                HStack(spacing: 8) {
                    Circle().fill(Color.red).frame(width: 12, height: 12)
                    Text("REC  \(remaining) s").font(.headline.monospacedDigit())
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 20)
                Spacer()
            }

        case .processing:
            ZStack {
                Color.black.opacity(0.7).ignoresSafeArea()
                VStack(spacing: 16) {
                    ProgressView(value: Double(progress)).frame(width: 220)
                    Text("Elaborazione video… \(Int(progress * 100))%")
                }
            }

        case .result:
            EmptyView()
        }
    }

    // MARK: - Flusso: conto alla rovescia → registra → elabora → risultato

    private func makeOptions(_ theme: Theme) -> ProcessOptions {
        var o = ProcessOptions(speedFactor: settings.speed.factor,
                               overlayMode: theme.overlayMode)
        o.ramp = settings.speed.isRamp
        o.mirror = settings.mirrorVideo
        o.filter = settings.filter
        o.effect = settings.effect
        o.overlay = settings.overlayImage(for: theme)
        if settings.useAnimOverlay { o.animatedOverlay = settings.fileURL(.anim, for: theme) }
        if settings.useIntro {
            o.introURL = settings.fileURL(.intro, for: theme)
            o.introLogo = true
        }
        if settings.useOutro {
            o.outroURL = settings.fileURL(.outro, for: theme)
            o.outroLogo = true
        }
        o.musicURL = settings.nextMusicURL()
        o.musicStart = Double(settings.musicStart)
        return o
    }

    private func setLight(_ on: Bool) {
        guard settings.useLight || !on else { return }
        lightOn = on
        if settings.useFrontCamera {
            if on {
                savedBrightness = UIScreen.main.brightness
                UIScreen.main.brightness = 1
            } else if let b = savedBrightness {
                UIScreen.main.brightness = b
                savedBrightness = nil
            }
        } else {
            camera.setTorch(on)
        }
    }

    private func finishRaw(_ raw: URL) async {
        if settings.keepOriginals { _ = await PhotoSaver.save(raw) }
        try? FileManager.default.removeItem(at: raw)
    }

    private func recoverPending() {
        let files = pendingRaw
        pendingRaw = []
        for f in files { enqueue(raw: f, options: makeOptions(settings.current)) }
    }

    private func uploadToCloud(_ output: URL) {
        guard settings.cloudEnabled else { return }
        let provider = settings.cloudProvider
        let s3 = settings.s3Config
        let clientID = settings.driveClientID.trimmingCharacters(in: .whitespaces)
        let secret = settings.driveSecret.trimmingCharacters(in: .whitespaces)
        let event = settings.eventName.trimmingCharacters(in: .whitespaces)
        let useGallery = settings.useGallery
        if provider == .s3 && s3 == nil { return }
        if provider == .drive && (clientID.isEmpty || !GoogleDrive.isLinked) {
            uploadState[output] = "Upload non riuscito (Google Drive non collegato). Il QR usa la rete locale."
            return
        }
        uploadState[output] = "Upload online in corso…"
        Task { @MainActor in
            do {
                let link: String
                switch provider {
                case .drive:
                    let up = try await GoogleDrive.upload(file: output, clientID: clientID, secret: secret,
                                                          event: event)
                    if useGallery {
                        var c = URLComponents(string: "https://siuxo86.github.io/Booth360/")!
                        c.queryItems = [URLQueryItem(name: "f", value: up.folderID),
                                        URLQueryItem(name: "v", value: up.fileID),
                                        URLQueryItem(name: "n", value: event.isEmpty ? nil : event)]
                        link = c.url!.absoluteString
                    } else {
                        link = up.viewLink
                    }
                case .s3:
                    let key = "booth/\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8).lowercased()).mp4"
                    link = try await S3Uploader.upload(file: output, key: key, cfg: s3!)
                }
                cloudLinks[output] = link
                uploadState[output] = "Link online pronto"
            } catch {
                uploadState[output] = "Upload non riuscito (\(error.localizedDescription)). Il QR usa la rete locale."
            }
        }
    }

    private func enqueue(raw: URL, options: ProcessOptions) {
        queued += 1
        let previous = chain
        chain = Task { @MainActor in
            await previous?.value
            do {
                let output = try await VideoProcessor.process(input: raw, options: options) { _ in }
                let saved = await PhotoSaver.save(output)
                server.serve(output)
                lastSaved = saved
                lastResult = output
                await finishRaw(raw)
                uploadToCloud(output)
            } catch {
                errorMessage = error.localizedDescription
            }
            freeGB = FreeSpace.gb()
            queued -= 1
        }
    }

    private func startBooth() {
        if let gb = FreeSpace.gb() {
            freeGB = gb
            if gb < 1.5 {
                errorMessage = String(format: "Spazio insufficiente: solo %.1f GB liberi. Libera spazio sull'iPhone prima di registrare.", gb)
                return
            }
        }
        Task { @MainActor in
            do {
                setLight(true)
                if settings.countdown > 0 {
                    for n in stride(from: settings.countdown, to: 0, by: -1) {
                        phase = .countdown(n)
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                }

                phase = .recording
                remaining = settings.recordSeconds
                let ticker = Task { @MainActor in
                    while remaining > 0 && !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        remaining -= 1
                    }
                }

                let raw: URL
                do {
                    raw = try await record(seconds: settings.recordSeconds)
                } catch {
                    ticker.cancel()
                    throw error
                }
                ticker.cancel()
                setLight(false)

                let options = makeOptions(settings.current)

                if settings.backgroundProcessing {
                    phase = .idle
                    enqueue(raw: raw, options: options)
                } else {
                    phase = .processing
                    progress = 0
                    let output = try await VideoProcessor.process(input: raw, options: options) { p in
                        Task { @MainActor in progress = p }
                    }
                    await finishRaw(raw)

                    savedToPhotos = await PhotoSaver.save(output)
                    server.serve(output)
                    phase = .result(output)
                    uploadToCloud(output)
                    freeGB = FreeSpace.gb()
                }
            } catch {
                setLight(false)
                errorMessage = error.localizedDescription
                phase = .idle
            }
        }
    }

    private func record(seconds: Int) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            camera.startRecording { result in
                continuation.resume(with: result)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) {
                camera.stopRecording()
            }
        }
    }
}

// MARK: - Schermata risultato

struct ResultView: View {
    let url: URL
    let qrURL: String?
    let online: Bool
    let status: String?
    let saved: Bool
    let onRetry: () -> Void
    let onNew: () -> Void

    @State private var showShare = false

    var body: some View {
        VStack(spacing: 14) {
            LoopingPlayer(url: url)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal)

            if let qrURL, let qr = QRCode.image(from: qrURL) {
                HStack(spacing: 16) {
                    Image(uiImage: qr)
                        .resizable()
                        .interpolation(.none)
                        .frame(width: 120, height: 120)
                        .background(Color.white)
                        .cornerRadius(8)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Inquadra per scaricare").font(.headline)
                        Text(online ? "Il link è online: funziona anche con la rete dati." : "Il telefono dell'ospite deve essere sullo stesso Wi‑Fi (o sull'hotspot) di questo iPhone.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal)
            } else {
                Text("QR non disponibile: collega l'iPhone a un Wi‑Fi o attiva l'hotspot.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Text(saved ? "Salvato in Foto ✓" : "Non salvato in Foto (permesso negato?)")
                .font(.caption)
            if let status {
                Text(status).font(.caption).multilineTextAlignment(.center).padding(.horizontal)
                if status.hasPrefix("Upload non riuscito") {
                    Button("Riprova upload", action: onRetry).buttonStyle(.bordered)
                }
            }

            HStack(spacing: 12) {
                Button("Condividi / AirDrop") { showShare = true }
                    .buttonStyle(.borderedProminent)
                Button("Nuovo video", action: onNew)
                    .buttonStyle(.bordered)
            }
        }
        .padding(.vertical)
        .sheet(isPresented: $showShare) { ShareSheet(items: [url]) }
    }
}

struct LoopingPlayer: View {
    let url: URL
    @State private var player = AVPlayer()

    var body: some View {
        VideoPlayer(player: player)
            .onAppear {
                player.replaceCurrentItem(with: AVPlayerItem(url: url))
                player.play()
            }
            .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { _ in
                player.seek(to: .zero)
                player.play()
            }
            .onDisappear { player.pause() }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
