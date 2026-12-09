import UIKit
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
    @State private var cancelled = false
    @State private var lastStart = Date.distantPast
    @State private var stopBox = StopBox()
    @State private var cancelNotice = false
    @State private var endNotice: String?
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
    @StateObject private var uploads = UploadQueue()
    @State private var pendingRaw: [URL] = []
    @State private var didAutoRecover = false
    @State private var freeGB: Double?
    @State private var driveIssue: String?
    @State private var driveChecked = false
    @State private var driveChecking = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if case .result(let url) = phase {
                ResultView(url: url,
                           qrURL: eventLink ?? uploads.links[url.lastPathComponent] ?? server.urlString,
                           online: eventLink != nil || uploads.links[url.lastPathComponent] != nil,
                           status: uploadStatus(url),
                           saved: savedToPhotos,
                           onRetry: { uploads.kick() }) {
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
                if settings.volumeStart {
                    Button("") { handleRemote() }
                        .keyboardShortcut(.space, modifiers: [])
                        .frame(width: 0, height: 0)
                        .opacity(0)
                }
            }
            if let msg = endNotice {
                EndOverlay(message: msg, style: settings.endStyle)
                    .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: endNotice)
        .overlay(alignment: .bottom) { bottomNotices }
        .onAppear {
            let st = settings
            uploads.configProvider = {
                guard st.cloudEnabled else { return nil }
                return UploadConfig(provider: st.cloudProvider, s3: st.s3Config,
                                    clientID: st.driveClientID.trimmingCharacters(in: .whitespaces),
                                    secret: st.driveSecret.trimmingCharacters(in: .whitespaces),
                                    event: st.fullEventName,
                                    useGallery: st.useGallery)
            }
            uploads.start()
            pendingRaw = RawStore.pending()
            if !didAutoRecover {
                didAutoRecover = true
                if !pendingRaw.isEmpty { recoverPending() }
            }
            freeGB = FreeSpace.gb()
            volume.onPress = {
                guard !showSettings, settings.volumeStart else { return }
                handleRemote()
            }
            if settings.volumeStart { volume.start() }
            camera.requestAndConfigure(targetFPS: settings.targetFPS, front: settings.useFrontCamera)
            server.start()
            UIApplication.shared.isIdleTimerDisabled = true   // schermo sempre acceso durante l'evento
        }
        .task {
            // controllo di Google Drive: subito, poi ogni minuto finché l'app è aperta
            while !Task.isCancelled {
                await checkDrive()
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
        .onChange(of: scenePhase) { if $0 == .active { Task { await checkDrive() } } }
        .onChange(of: showSettings) { if !$0 { Task { await checkDrive() } } }
        .onChange(of: driveIssue) { if $0 != nil { UINotificationFeedbackGenerator().notificationOccurred(.error) } }
        .onChange(of: uploads.online) { if $0 { Task { await checkDrive() } } }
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
    }

    // MARK: - Controllo Google Drive

    private func checkDrive() async {
        freeGB = FreeSpace.gb()
        guard settings.cloudEnabled, settings.cloudProvider == .drive else {
            driveIssue = nil
            driveChecked = true
            return
        }
        guard !driveChecking else { return }
        driveChecking = true
        let result = await GoogleDrive.healthCheck(
            clientID: settings.driveClientID.trimmingCharacters(in: .whitespaces),
            secret: settings.driveSecret.trimmingCharacters(in: .whitespaces),
            event: settings.fullEventName)
        driveIssue = result
        if let n = GoogleDrive.healNotice {
            errorMessage = n
            GoogleDrive.healNotice = nil
        }
        driveChecked = true
        driveChecking = false
    }

    /// Il problema più importante da mostrare adesso (nil = tutto a posto)
    private var cloudProblem: String? {
        if !settings.cloudEnabled {
            return "L'invio online è DISATTIVATO: i video NON vanno su Drive. Attivalo in Impostazioni → «Carica i video su cloud»."
        }
        if !uploads.online {
            return "Nessuna connessione a internet: i video restano nel telefono e partono da soli quando torna la rete."
        }
        if settings.cloudProvider == .drive, let d = driveIssue { return d }
        if uploads.pending > 0, let e = uploads.lastError {
            return "L'ultimo invio online non è riuscito (\(e)). Riprovo da solo."
        }
        return nil
    }

    private func notice(_ text: String, dismiss: (() -> Void)? = nil, retry: Bool = false,
                        color: Color = Color.red) -> some View {
        VStack(spacing: 8) {
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.bold())
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 10) {
                if retry {
                    Button { Task { await checkDrive(); uploads.kick() } } label: {
                        Text(driveChecking ? "Controllo…" : "Ricontrolla")
                            .font(.footnote.bold())
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.white.opacity(0.25), in: Capsule())
                    }
                    Button { showSettings = true } label: {
                        Text("Apri impostazioni")
                            .font(.footnote.bold())
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.white.opacity(0.25), in: Capsule())
                    }
                }
                if let dismiss {
                    Button(action: dismiss) {
                        Text("OK, ho capito")
                            .font(.footnote.bold())
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.white.opacity(0.25), in: Capsule())
                    }
                }
                Spacer()
            }
        }
        .padding(12)
        .background(color.opacity(0.92), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal)
    }

    /// Tutti gli avvisi in basso: non bloccano mai, si può sempre proseguire
    @ViewBuilder
    private var bottomNotices: some View {
        VStack(spacing: 8) {
            if let e = errorMessage {
                notice(e, dismiss: { errorMessage = nil })
            }
            if let e = camera.errorText {
                notice("Fotocamera: \(e)")
            }
            if let gb = freeGB, gb < 5 {
                notice(String(format: "Spazio sul telefono quasi finito: %.1f GB liberi. Libera spazio prima che finisca, altrimenti i video non si salvano.", gb),
                       color: gb < 1.5 ? Color.red : Color.orange)
            }
            if let p = cloudProblem {
                notice(p, retry: true)
            }
        }
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var driveBanner: some View {
        if let p = cloudProblem {
            VStack(spacing: 8) {
                Label(p, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.bold())
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 10) {
                    Button { Task { await checkDrive(); uploads.kick() } } label: {
                        Text(driveChecking ? "Controllo…" : "Ricontrolla")
                            .font(.footnote.bold())
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.white.opacity(0.25), in: Capsule())
                    }
                    Button { showSettings = true } label: {
                        Text("Apri impostazioni")
                            .font(.footnote.bold())
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.white.opacity(0.25), in: Capsule())
                    }
                    Spacer()
                }
            }
            .padding(12)
            .background(Color.red.opacity(0.9), in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal)
        }
    }

    // MARK: - Interfaccia sopra l'anteprima

    @ViewBuilder
    private var overlayUI: some View {
        switch phase {
        case .idle:
            VStack {
                HStack {
                    if let gb = freeGB, gb < 5 {
                        Text(String(format: "%.1f GB liberi", gb))
                            .font(.caption.bold())
                            .padding(8)
                            .background(Color.red.opacity(0.8), in: Capsule())
                    }
                    if settings.cloudEnabled && uploads.pending > 0 {
                        Text(uploads.online ? "☁︎ \(uploads.pending) in invio" : "☁︎ \(uploads.pending) in attesa di rete")
                            .font(.caption.bold())
                            .padding(8)
                            .background(Color.orange.opacity(0.85), in: Capsule())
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

                if cancelNotice {
                    Text("Video annullato: non verrà inviato")
                        .font(.subheadline.bold())
                        .padding(10)
                        .background(Color.red.opacity(0.85), in: Capsule())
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
                if settings.showStartButton || !settings.volumeStart {
                    Button(action: startBooth) {
                        ZStack {
                            Circle().stroke(Color.white, lineWidth: 4).frame(width: 90, height: 90)
                            Circle().fill(Color.red).frame(width: 72, height: 72)
                        }
                    }
                    .padding(.bottom, 14)
                }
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
            }

        case .countdown(let n):
            VStack {
                if settings.showAlerts && !settings.startAlert.isEmpty {
                    alertBanner(settings.startAlert, color: .green)
                        .padding(.top, 50)
                }
                Spacer()
                Text("\(n)")
                    .font(.system(size: 220, weight: .heavy))
                    .foregroundColor(.white)
                    .shadow(radius: 10)
                Spacer()
                if !settings.volumeStart { cancelButton }
            }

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
                if !settings.volumeStart { cancelButton }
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

    private func alertBanner(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 30, weight: .heavy))
            .multilineTextAlignment(.center)
            .foregroundColor(.white)
            .padding(.horizontal, 24).padding(.vertical, 14)
            .background(color.opacity(0.9), in: RoundedRectangle(cornerRadius: 20))
            .padding(.horizontal)
            .shadow(radius: 8)
    }

    private func showEndNotice() {
        guard settings.showAlerts else { return }
        if settings.endSound { Ding.play() }
        guard !settings.endAlert.isEmpty else { return }
        endNotice = settings.endAlert
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            endNotice = nil
        }
    }

    private var cancelButton: some View {
        Button { cancelBooth() } label: {
            Label("Annulla il video (non verrà inviato)", systemImage: "xmark.circle.fill")
                .font(.subheadline.bold())
                .padding(12)
                .background(.ultraThinMaterial, in: Capsule())
        }
        .padding(.bottom, 40)
    }

    /// Tasto del telecomando (volume su): avvia, oppure annulla se il video è già partito
    private func handleRemote() {
        switch phase {
        case .idle:
            startBooth()
        case .countdown, .recording:
            // ignora un doppio tocco involontario subito dopo l'avvio
            if Date().timeIntervalSince(lastStart) > 1.5 { cancelBooth() }
        default:
            break
        }
    }

    private func cancelBooth() {
        cancelled = true
        stopBox.work?.cancel()
        if camera.isRecording { camera.stopRecording() }
    }

    // MARK: - Flusso: conto alla rovescia → registra → elabora → risultato

    private func makeOptions(_ theme: Theme) -> ProcessOptions {
        var o = ProcessOptions(speedFactor: settings.speed.factor,
                               overlayMode: theme.overlayMode)
        o.ramp = settings.speed.isRamp
        o.speedStyle = settings.speed
        o.mirror = settings.mirrorVideo
        o.filter = settings.filter
        o.effect = settings.effect
        o.pulse = settings.fxPulse
        o.flash = settings.fxFlash
        o.vignette = settings.fxVignette
        o.glow = settings.fxGlow
        let evText = settings.displayEventName.replacingOccurrences(of: " - ", with: "\n")
        o.overlayText = (settings.fxText && !evText.isEmpty) ? evText : nil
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
        // i brani integrati sono già tagliati sulla parte ritmica: l'«inizio musica» vale solo per i tuoi brani
        let builtIn = o.musicURL.map { $0.path.hasPrefix(Bundle.main.bundlePath) } ?? false
        o.musicStart = builtIn ? 0 : Double(settings.musicStart)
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
        uploads.add(output)
    }

    private var eventLink: String? {
        guard settings.cloudEnabled, settings.cloudProvider == .drive, settings.useGallery,
              let f = GoogleDrive.cachedFolder(event: settings.fullEventName)
        else { return nil }
        return Gallery.link(folder: f, event: settings.fullEventName)
    }

    private func uploadStatus(_ url: URL) -> String? {
        guard settings.cloudEnabled else { return nil }
        if uploads.links[url.lastPathComponent] != nil { return "Video online ✓" }
        if uploads.pending == 0 { return nil }
        if !uploads.online { return "In attesa di internet: il video partirà da solo appena torna la rete (\(uploads.pending) in coda)." }
        if let e = uploads.lastError { return "Upload non riuscito (\(e)). Riprovo da solo." }
        return "Invio online in corso… (\(uploads.pending) in coda)"
    }

    private func enqueue(raw: URL, options: ProcessOptions) {
        queued += 1
        let previous = chain
        chain = Task { @MainActor in
            await previous?.value
            var bg = UIBackgroundTaskIdentifier.invalid
            bg = UIApplication.shared.beginBackgroundTask(withName: "elabora") {
                UIApplication.shared.endBackgroundTask(bg); bg = .invalid
            }
            defer { if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) } }
            do {
                let output = try await VideoProcessor.process(input: raw, options: options) { _ in }
                let saved = await PhotoSaver.save(output)
                server.serve(output)
                lastSaved = saved
                if !saved {
                    errorMessage = "Attenzione: il video NON è stato salvato nella galleria dell'iPhone (spazio finito o permesso Foto negato). È comunque nella coda di invio online."
                }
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
        }
        cancelled = false
        lastStart = Date()
        Task { @MainActor in
            do {
                setLight(true)
                if settings.countdown > 0 {
                    for n in stride(from: settings.countdown, to: 0, by: -1) {
                        phase = .countdown(n)
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                        if cancelled { break }
                    }
                }
                if cancelled {
                    setLight(false)
                    phase = .idle
                    showCancelNotice()
                    return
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

                if cancelled {
                    // video annullato a mano: si scarta e non viene inviato
                    try? FileManager.default.removeItem(at: raw)
                    phase = .idle
                    showCancelNotice()
                    return
                }

                let options = makeOptions(settings.current)
                showEndNotice()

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

    private func showCancelNotice() {
        cancelNotice = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            cancelNotice = false
        }
    }

    private func record(seconds: Int) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            camera.startRecording { result in
                continuation.resume(with: result)
            }
            let work = DispatchWorkItem { camera.stopRecording() }
            stopBox.work = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: work)
            if cancelled { work.cancel(); camera.stopRecording() }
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


/// Tiene il timer di stop della registrazione, così si può annullare senza fermare un video successivo
final class StopBox {
    var work: DispatchWorkItem?
}


/// Suono di fine ripresa: due note brevi generate al volo (nessun file da aggiungere)
enum Ding {
    private static var player: AVAudioPlayer?

    static func play() {
        let rate = 44100
        let count = Int(Double(rate) * 0.9)
        var pcm = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / Double(rate)
            let f = t < 0.32 ? 880.0 : 1320.0
            let local = t < 0.32 ? t : t - 0.32
            let env = exp(-4.0 * local) * min(1.0, local * 200)
            pcm[i] = Int16(max(-1, min(1, sin(2 * .pi * f * t) * env)) * 24000)
        }
        var data = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        data.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + count * 2))
        data.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1)
        u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        data.append("data".data(using: .ascii)!); u32(UInt32(count * 2))
        pcm.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
        player = try? AVAudioPlayer(data: data)
        player?.volume = 1.0
        player?.play()
    }
}


/// Logo dell'app (l'icona), letto dal bundle; se non c'è, un cerchio con la scritta
enum AppLogo {
    static var image: UIImage? {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let name = files.last else { return nil }
        return UIImage(named: name)
    }
}

struct LogoBadge: View {
    let size: CGFloat
    let ring: Color

    /// Logo con scritta intera su fondo nero (file EndLogo.png nel pacchetto)
    private static let wide: UIImage? = {
        guard let path = Bundle.main.path(forResource: "EndLogo", ofType: "png") else { return nil }
        return UIImage(contentsOfFile: path)
    }()

    var body: some View {
        if let img = Self.wide {
            Image(uiImage: img)
                .resizable()
                .scaledToFit()
                .frame(width: size * 1.9)
                .padding(18)
                .background(Color.black, in: RoundedRectangle(cornerRadius: 22))
        } else {
            Group {
                if let icon = AppLogo.image {
                    Image(uiImage: icon).resizable().scaledToFill()
                } else {
                    ZStack {
                        Color.black
                        VStack(spacing: 2) {
                            Text("MAGIC").font(.system(size: size * 0.12, weight: .regular)).foregroundColor(.white)
                            Text("PARTY").font(.system(size: size * 0.17, weight: .bold)).foregroundColor(Color(red: 0.83, green: 0.69, blue: 0.22))
                            Text("BOOTH").font(.system(size: size * 0.12, weight: .regular)).foregroundColor(.white)
                        }
                    }
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .overlay(Circle().stroke(ring, lineWidth: 4))
        }
    }
}

struct EndOverlay: View {
    let message: String
    let style: EndStyle

    private let gold = Color(red: 0.83, green: 0.69, blue: 0.22)

    var body: some View {
        ZStack {
            switch style {
            case .nero:
                Color.black.opacity(0.96).ignoresSafeArea()
                VStack(spacing: 22) {
                    LogoBadge(size: 190, ring: gold)
                    Rectangle().fill(gold).frame(width: 90, height: 3)
                    Text(message)
                        .font(.system(size: 46, weight: .heavy))
                        .foregroundColor(gold)
                        .multilineTextAlignment(.center)
                }
                .padding()
            case .oro:
                gold.ignoresSafeArea()
                Confetti()
                VStack(spacing: 22) {
                    LogoBadge(size: 180, ring: .white)
                    Text(message)
                        .font(.system(size: 46, weight: .heavy))
                        .foregroundColor(.black)
                        .multilineTextAlignment(.center)
                }
                .padding()
            case .verde:
                Color.green.opacity(0.92).ignoresSafeArea()
                VStack(spacing: 18) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 130, weight: .bold))
                    Text(message)
                        .font(.system(size: 44, weight: .heavy))
                        .multilineTextAlignment(.center)
                }
                .foregroundColor(.white)
                .padding()
            }
        }
    }
}

struct Confetti: View {
    private let pieces: [(x: CGFloat, y: CGFloat, r: Double, white: Bool, round: Bool)] = (0..<28).map { i in
        let g = Double(i)
        return (CGFloat((sin(g * 12.9898) * 43758.5453).truncatingRemainder(dividingBy: 1)).magnitude,
                CGFloat((sin(g * 78.233) * 12345.6789).truncatingRemainder(dividingBy: 1)).magnitude,
                g * 37, i % 2 == 0, i % 3 == 0)
    }

    var body: some View {
        GeometryReader { geo in
            ForEach(0..<pieces.count, id: \.self) { i in
                let p = pieces[i]
                Group {
                    if p.round { Circle() } else { RoundedRectangle(cornerRadius: 2) }
                }
                .foregroundColor(p.white ? .white : .black)
                .frame(width: 12, height: 12)
                .rotationEffect(.degrees(p.r))
                .position(x: p.x * geo.size.width, y: p.y * geo.size.height)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}
