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

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if case .result(let url) = phase {
                ResultView(url: url, qrURL: server.urlString, saved: savedToPhotos) {
                    phase = .idle
                }
            } else {
                CameraPreview(session: camera.session).ignoresSafeArea()
                overlayUI
            }
        }
        .onAppear {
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

    private func startBooth() {
        Task { @MainActor in
            do {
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

                phase = .processing
                progress = 0
                let theme = settings.current
                let options = ProcessOptions(speedFactor: settings.speed.factor,
                                             ramp: settings.speed.isRamp,
                                             mirror: settings.mirrorVideo,
                                             overlay: settings.overlayImage(for: theme),
                                             overlayMode: theme.overlayMode,
                                             musicURL: settings.nextMusicURL())
                let output = try await VideoProcessor.process(input: raw, options: options) { p in
                    Task { @MainActor in progress = p }
                }
                try? FileManager.default.removeItem(at: raw)

                savedToPhotos = await PhotoSaver.save(output)
                server.serve(output)
                phase = .result(output)
            } catch {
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
    let saved: Bool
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
                        Text("Il telefono dell'ospite deve essere sullo stesso Wi‑Fi (o sull'hotspot) di questo iPhone.")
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
