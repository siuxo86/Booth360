import UIKit
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation

enum ImportKind {
    case music, anim, intro, outro, backup

    var types: [UTType] {
        switch self {
        case .music: return [.audio]
        case .anim: return [.gif, .png, .movie]
        case .intro, .outro: return [.movie]
        case .backup: return [.data]
        }
    }
}

final class MusicPreview: ObservableObject {
    @Published var playing = false
    private var player: AVAudioPlayer?

    func toggle(url: URL?, start: Int) {
        if playing {
            player?.stop()
            playing = false
            return
        }
        guard let url, let p = try? AVAudioPlayer(contentsOf: url) else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        p.currentTime = Double(start) < p.duration - 1 ? Double(start) : 0
        p.play()
        player = p
        playing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            if let self, self.player === p {
                p.stop()
                self.playing = false
            }
        }
    }

    func stop() {
        player?.stop()
        playing = false
    }
}

struct SettingsView: View {
    @ObservedObject var settings: BoothSettings
    @Environment(\.dismiss) private var dismiss

    @State private var logoItem: PhotosPickerItem?
    @State private var showImporter = false
    @State private var importKind: ImportKind = .music
    @StateObject private var preview = MusicPreview()
    @State private var backupURL: URL?
    @State private var infoMessage: String?
    @StateObject private var linker = DriveLinker()
    @State private var showEventQR = false
    @State private var confirmNewEvent = false
    @State private var linkMessage: String?
    @State private var shareItems: [Any] = []
    @State private var showShare = false

    private var linkReady: Bool {
        GoogleDrive.isLinked && settings.cloudProvider == .drive && !settings.fullEventName.isEmpty
    }

    private func eventLinkString() async -> String? {
        let ev = settings.fullEventName
        do {
            let folder = try await GoogleDrive.eventFolder(clientID: settings.driveClientID.trimmingCharacters(in: .whitespaces),
                                                           secret: settings.driveSecret.trimmingCharacters(in: .whitespaces),
                                                           event: ev)
            return Gallery.link(folder: folder, event: ev)
        } catch {
            linkMessage = "Non riesco a creare il link: \(error.localizedDescription)"
            return nil
        }
    }

    private func copyEventLink() async {
        linkMessage = "Preparo il link…"
        if let l = await eventLinkString() {
            UIPasteboard.general.string = l
            linkMessage = "Link copiato ✓ Incollalo dove vuoi (WhatsApp, SMS…)"
        }
    }

    private func shareEventLink() async {
        linkMessage = "Preparo il link…"
        if let l = await eventLinkString() {
            linkMessage = nil
            shareItems = [l]
            showShare = true
        }
    }
    @State private var confirmDelete = false

    private var themeBinding: Binding<UUID> {
        Binding(get: { settings.current.id }, set: { settings.selectedID = $0 })
    }

    private var nameBinding: Binding<String> {
        Binding(get: { settings.current.name },
                set: { n in settings.updateCurrent { $0.name = n } })
    }

    private var overlayModeBinding: Binding<OverlayMode> {
        Binding(get: { settings.current.overlayMode },
                set: { m in settings.updateCurrent { $0.overlayMode = m } })
    }

    @ViewBuilder
    private func fileRow(_ title: String, name: String?, kind: ThemeFileKind, importer: ImportKind) -> some View {
        HStack {
            Button(name == nil ? "\(title): scegli…" : "\(title): cambia…") {
                importKind = importer
                showImporter = true
            }
            if let name {
                Spacer()
                Text(name).font(.caption).foregroundColor(.secondary)
                Button("Rimuovi", role: .destructive) { settings.removeFile(kind) }
                    .buttonStyle(.borderless)
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Nome dell'evento (es. Matrimonio Rossi)", text: $settings.eventName)
                        .font(.headline)
                    DatePicker("Data dell'evento", selection: $settings.eventDate, displayedComponents: .date)
                    if !settings.fullEventName.isEmpty {
                        Text("Cartella online: Magic Party Booth - \(settings.fullEventName)")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    Button { confirmNewEvent = true } label: {
                        Label("Crea nuovo evento", systemImage: "plus.circle.fill")
                    }
                    .confirmationDialog("Iniziare un nuovo evento?", isPresented: $confirmNewEvent, titleVisibility: .visible) {
                        Button("Sì, nuovo evento") {
                            GoogleDrive.forgetFolder(event: settings.fullEventName)
                            settings.eventName = ""
                            settings.eventDate = Date()
                        }
                        Button("Annulla", role: .cancel) {}
                    } message: {
                        Text("Nome e data si azzerano e il prossimo video va in una cartella nuova su Drive. I video già caricati restano dove sono.")
                    }
                    Button { showEventQR = true } label: {
                        Label("Vedi il QR code dell'evento", systemImage: "qrcode")
                    }
                    .disabled(!linkReady)
                    Button {
                        Task { await copyEventLink() }
                    } label: {
                        Label("Copia il link dell'evento", systemImage: "doc.on.doc")
                    }
                    .disabled(!linkReady)
                    Button {
                        Task { await shareEventLink() }
                    } label: {
                        Label("Invia il link (WhatsApp…)", systemImage: "paperplane")
                    }
                    .disabled(!linkReady)
                    NavigationLink("Eventi creati (rivedi i QR)") { EventListView() }
                    if let m = linkMessage {
                        Text(m).font(.footnote).foregroundColor(.secondary)
                    }
                } header: {
                    Text("Evento di stasera")
                } footer: {
                    Text("Compare nel nome dei video, nella cartella online e nella pagina degli ospiti.")
                }

                Section {
                    Toggle("Fotocamera frontale", isOn: $settings.useFrontCamera)
                    Toggle("Specchia il video", isOn: $settings.mirrorVideo)
                    Toggle("Mostra lo zoom", isOn: $settings.showZoom)
                    Stepper("Durata: \(settings.recordSeconds) s",
                            value: $settings.recordSeconds, in: 3...30)
                    Picker("Conto alla rovescia", selection: $settings.countdown) {
                        Text("Nessuno").tag(0)
                        Text("3 s").tag(3)
                        Text("5 s").tag(5)
                    }
                    Picker("Fotogrammi al secondo", selection: $settings.targetFPS) {
                        ForEach([240, 120, 60, 30], id: \.self) { Text("\($0) fps").tag($0) }
                    }
                    Picker("Velocità", selection: $settings.speed) {
                        ForEach(SpeedOption.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.menu)
                } header: {
                    Text("Registrazione")
                } footer: {
                    Text("Rampa: velocità normale, poi rallentatore al centro, poi di nuovo normale. Lento all'inizio: parte al rallentatore e poi va a velocità normale. Lento alla fine: normale, poi rallentatore negli ultimi secondi. Veloce ×2: il video va al doppio della velocità (dura la metà). Per uno slow motion fluido usa 240 o 120 fps e tanta luce.")
                }

                Section("Logo / cornice del tema") {
                    Picker("Overlay", selection: overlayModeBinding) {
                        ForEach(OverlayMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    PhotosPicker("Scegli immagine (PNG trasparente)", selection: $logoItem, matching: .images)
                    if let img = settings.overlayImage(for: settings.current) {
                        HStack {
                            Image(uiImage: img)
                                .resizable().scaledToFit()
                                .frame(height: 50)
                                .background(Color.gray.opacity(0.3))
                            Spacer()
                            Button("Rimuovi", role: .destructive) { settings.removeOverlay() }
                        }
                    }
                }

                Section {
                    Picker("Effetto", selection: $settings.effect) {
                        ForEach(EffectOption.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Filtro", selection: $settings.filter) {
                        ForEach(FilterOption.allCases) { Text($0.rawValue).tag($0) }
                    }
                } header: {
                    Text("Effetti e filtri")
                } footer: {
                    Text("Reverse: il video al contrario. Boomerang: avanti e poi indietro. Fermo immagine: a metà il video si blocca quasi su un'immagine per un secondo, poi riparte. L'elaborazione dura un po' di più.\n\nFiltri: Bianco e nero, Seppia = colori d'epoca. Vivace e Pop = colori più forti. Vintage e Caldo = look da vecchia foto. Neon = colori accesi con un alone luminoso. Cinema = look da film con bordi scuri. Sogno = immagine morbida e luminosa. Fumetto = sembra disegnato a fumetto. Pixel = immagine a quadratoni, come un videogioco antico. Caleidoscopio = l'immagine si ripete a specchio come in un caleidoscopio. Lente = il centro si ingrandisce come in uno specchio deformante. Contorni neon = solo i contorni, luminosi su sfondo nero.")
                }

                Section {
                    Toggle("Zoom a ritmo di musica", isOn: $settings.fxPulse)
                    Toggle("Lampi di luce a ritmo", isOn: $settings.fxFlash)
                    Toggle("Bordi scuri (vignetta)", isOn: $settings.fxVignette)
                    Toggle("Alone luminoso", isOn: $settings.fxGlow)
                    Toggle("Scritta con nome e data dell'evento", isOn: $settings.fxText)
                } header: {
                    Text("Effetti extra")
                } footer: {
                    Text("Zoom a ritmo: l'immagine pulsa leggermente come un battito, come in discoteca. Lampi di luce: un breve lampo chiaro ogni due battiti. Bordi scuri: i lati del video si scuriscono e il centro risalta. Alone luminoso: le luci e i colori chiari brillano. Scritta: il nome e la data dell'evento (quelli scritti sopra, in «Evento di stasera») compaiono in basso sul video. Sono tutti spenti all'inizio: provali con un video di prova prima di usarli all'evento. Il ritmo è fisso (circa 125 battiti al minuto) e non segue la musica nota per nota.")
                }

                Section {
                    Toggle("Intro prima del video", isOn: $settings.useIntro)
                    fileRow("Video intro", name: settings.current.introFile, kind: .intro, importer: .intro)
                    Toggle("Outro dopo il video", isOn: $settings.useOutro)
                    fileRow("Video outro", name: settings.current.outroFile, kind: .outro, importer: .outro)
                } header: {
                    Text("Intro e outro")
                } footer: {
                    Text("Se non scegli un video, l'app crea da sola una clip con il logo animato del tema (serve il logo caricato sopra).")
                }

                Section {
                    Toggle("Usa overlay animato", isOn: $settings.useAnimOverlay)
                    fileRow("File overlay", name: settings.current.animFile, kind: .anim, importer: .anim)
                } header: {
                    Text("Overlay animato")
                } footer: {
                    Text("GIF o PNG animato, oppure video MOV con trasparenza (HEVC con alpha). Prende il posto del logo fisso. «Cornice intera» lo mette a tutto schermo.")
                }

                Section {
                    Toggle("Elaborazione in background", isOn: $settings.backgroundProcessing)
                    Toggle("Luce (torcia / schermo)", isOn: $settings.useLight)
                } header: {
                    Text("Velocità e luce")
                } footer: {
                    Text("Background: finita la registrazione puoi girare subito il video dopo, mentre il precedente si elabora. Luce: con la fotocamera posteriore accende la torcia, con la frontale illumina lo schermo di bianco.")
                }

                Section {
                    Toggle("Carica i video su cloud", isOn: $settings.cloudEnabled)
                    Toggle("Galleria web con QR unico", isOn: $settings.useGallery)
                    Picker("Tema della galleria", selection: $settings.galleryTheme) {
                        Text("Nero e oro").tag("nero")
                        Text("Chiaro ed elegante").tag("chiaro")
                        Text("Festa (viola e rosa)").tag("festa")
                        Text("Romantico (rosa cipria)").tag("romantico")
                    }
                    Picker("Servizio", selection: $settings.cloudProvider) {
                        ForEach(CloudProvider.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if settings.cloudProvider == .drive {
                        TextField("ID client Google", text: $settings.driveClientID)
                        SecureField("Segreto client Google", text: $settings.driveSecret)
                        if linker.linked {
                            Text("Google Drive collegato ✓")
                            Button("Scollega Google Drive", role: .destructive) { linker.unlink() }
                        } else {
                            Button("Collega Google Drive") {
                                linker.link(clientID: settings.driveClientID, secret: settings.driveSecret)
                            }
                            .disabled(settings.driveClientID.isEmpty || settings.driveSecret.isEmpty)
                        }
                        if let code = linker.code {
                            Text(code).font(.system(.title, design: .monospaced).bold())
                            if let u = linker.url, let url = URL(string: u) {
                                Link("Apri la pagina Google e inserisci il codice", destination: url)
                            }
                        }
                        if !linker.status.isEmpty {
                            Text(linker.status).font(.caption)
                        }
                    } else {
                        TextField("Indirizzo (endpoint S3)", text: $settings.s3Endpoint)
                        TextField("Regione (es. eu-central-003)", text: $settings.s3Region)
                        TextField("Nome del bucket", text: $settings.s3Bucket)
                        TextField("Access key", text: $settings.s3Access)
                        SecureField("Secret key", text: $settings.s3Secret)
                        TextField("Indirizzo pubblico dei file", text: $settings.s3PublicBase)
                    }
                } header: {
                    Text("Link online (cloud)")
                } footer: {
                    Text("Dopo l'elaborazione il video viene caricato online e il QR porta al link, che funziona anche senza lo stesso Wi‑Fi. Con Google Drive i video finiscono nella cartella «Magic Party Booth» e chiunque abbia il link può guardarli. Se l'upload fallisce, il QR torna alla rete locale.")
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

                Section {
                    Toggle("Avvisi a schermo", isOn: $settings.showAlerts)
                    if settings.showAlerts {
                        Picker("Schermata di fine", selection: $settings.endStyle) {
                            ForEach(EndStyle.allCases) { Text($0.rawValue).tag($0) }
                        }
                        Toggle("Suono alla fine del video", isOn: $settings.endSound)
                        TextField("Messaggio d'inizio", text: $settings.startAlert)
                        TextField("Messaggio di fine", text: $settings.endAlert)
                    }
                } header: {
                    Text("Avvisi")
                } footer: {
                    Text("A inizio ripresa compare il primo messaggio, a fine ripresa il secondo a tutto schermo, verde, per 3 secondi, con un suono.")
                }

                Section {
                    Toggle("Conserva i video originali in Foto", isOn: $settings.keepOriginals)
                    Toggle("Avvio con tasti volume / telecomando", isOn: $settings.volumeStart)
                    Toggle("Mostra il tasto rosso di avvio", isOn: $settings.showStartButton)
                    if !settings.showStartButton && !settings.volumeStart {
                        Text("Il tasto resta visibile finché l'avvio con telecomando/tasti volume è spento, altrimenti non potresti avviare.")
                            .font(.footnote).foregroundColor(.orange)
                    }
                    Button("Esporta backup dei temi") {
                        do { backupURL = try settings.exportBackup() }
                        catch { infoMessage = error.localizedDescription }
                    }
                    Button("Ripristina backup dei temi") {
                        importKind = .backup
                        showImporter = true
                    }
                    if let gb = FreeSpace.gb() {
                        Text(String(format: "Spazio libero sull'iPhone: %.1f GB", gb))
                            .foregroundColor(gb < 5 ? .red : .secondary)
                    }
                } header: {
                    Text("Sicurezza e backup")
                } footer: {
                    Text("Le riprese originali vengono salvate subito e, se l'app si chiude durante l'elaborazione, alla riapertura compare «Recupera». Il telecomando Bluetooth da selfie funziona come tasto volume. Il backup contiene temi, loghi, musica, intro/outro e overlay (non i dati del cloud).")
                }

                Section {
                    Toggle("Playlist da ballo integrata (a caso)", isOn: $settings.useBuiltInMusic)
                    if settings.useBuiltInMusic {
                        Text("\(BoothSettings.builtInTracks.count) brani da ballo già dentro l'app, già tagliati sulle parti più ritmiche. Ogni video ne usa uno diverso, a caso.")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    ForEach(settings.current.musicFiles, id: \.self) { Text($0) }
                        .onDelete { offsets in
                            let names = offsets.map { settings.current.musicFiles[$0] }
                            names.forEach { settings.removeMusic($0) }
                        }
                    Button("Aggiungi brani dai File") {
                        importKind = .music
                        showImporter = true
                    }
                    Stepper("Inizio musica: \(settings.musicStart) s", value: $settings.musicStart, in: 0...180)
                    Button(preview.playing ? "Ferma anteprima" : "Anteprima musica dal punto scelto") {
                        preview.toggle(url: settings.firstMusicURL(), start: settings.musicStart)
                    }
                    .disabled(settings.current.musicFiles.isEmpty)
                } header: {
                    Text("Musica del tema")
                } footer: {
                    Text("Con la playlist integrata i tuoi brani si mescolano a quelli già nell'app, a caso; spenta, i tuoi brani si alternano uno dopo l'altro. Scorri a sinistra su un brano per toglierlo. Brani integrati da Pixabay (licenza Pixabay: uso libero, anche commerciale, senza citare l'autore).")
                }
            }
            .navigationTitle("Impostazioni")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fine") { dismiss() }
                }
            }
            .onChange(of: logoItem) { item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        await MainActor.run { settings.setOverlay(data: data) }
                    }
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: importKind.types,
                          allowsMultipleSelection: importKind == .music) { result in
                guard case .success(let urls) = result else { return }
                switch importKind {
                case .music: settings.addMusic(urls: urls)
                case .anim: if let u = urls.first { settings.setFile(.anim, from: u) }
                case .intro: if let u = urls.first { settings.setFile(.intro, from: u) }
                case .outro: if let u = urls.first { settings.setFile(.outro, from: u) }
                case .backup:
                    if let u = urls.first {
                        do {
                            try settings.restoreBackup(from: u)
                            infoMessage = "Backup ripristinato."
                        } catch {
                            infoMessage = error.localizedDescription
                        }
                    }
                }
            }
            .onDisappear { preview.stop() }
            .sheet(isPresented: Binding(get: { backupURL != nil },
                                        set: { if !$0 { backupURL = nil } })) {
                if let backupURL { ShareSheet(items: [backupURL]) }
            }
            .sheet(isPresented: $showEventQR) { EventQRView(settings: settings) }
            .sheet(isPresented: $showShare) { ActivityView(items: shareItems) }
            .alert("Booth360", isPresented: Binding(get: { infoMessage != nil },
                                                    set: { if !$0 { infoMessage = nil } })) {
                Button("OK") {}
            } message: {
                Text(infoMessage ?? "")
            }
            .confirmationDialog("Eliminare questo tema?", isPresented: $confirmDelete) {
                Button("Elimina", role: .destructive) { settings.deleteCurrentTheme() }
            }
        }
    }
}


@MainActor
final class DriveLinker: ObservableObject {
    @Published var code: String?
    @Published var url: String?
    @Published var status = ""
    @Published var linked = GoogleDrive.isLinked
    private var task: Task<Void, Never>?

    func link(clientID: String, secret: String) {
        task?.cancel()
        status = "Richiedo il codice a Google…"
        task = Task {
            do {
                let dc = try await GoogleDrive.requestDeviceCode(clientID: clientID.trimmingCharacters(in: .whitespaces))
                code = dc.userCode
                url = dc.verificationURL
                status = "Apri la pagina, inserisci il codice, scegli il tuo account e accetta. Poi torna qui."
                try await GoogleDrive.waitForAuthorization(clientID: clientID.trimmingCharacters(in: .whitespaces),
                                                           secret: secret.trimmingCharacters(in: .whitespaces),
                                                           code: dc)
                linked = true
                code = nil
                status = ""
            } catch {
                code = nil
                status = "Collegamento non riuscito: \(error.localizedDescription)"
            }
        }
    }

    func unlink() {
        task?.cancel()
        GoogleDrive.unlink()
        linked = false
        code = nil
        status = ""
    }
}


struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
