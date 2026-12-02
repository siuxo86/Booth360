import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var settings: BoothSettings
    @Environment(\.dismiss) private var dismiss

    @State private var logoItem: PhotosPickerItem?
    @State private var pickMusic = false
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

    var body: some View {
        NavigationStack {
            Form {
                Section("Tema evento") {
                    Picker("Tema", selection: themeBinding) {
                        ForEach(settings.themes) { Text($0.name).tag($0.id) }
                    }
                    TextField("Nome del tema", text: nameBinding)
                    Button("Nuovo tema") { settings.addTheme() }
                    if settings.themes.count > 1 {
                        Button("Elimina questo tema", role: .destructive) { confirmDelete = true }
                    }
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
                    .pickerStyle(.segmented)
                } header: {
                    Text("Registrazione")
                } footer: {
                    Text("Rampa: velocità normale, poi rallentatore al centro, poi di nuovo normale. Per uno slow motion fluido usa 240 o 120 fps e tanta luce.")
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
                    ForEach(settings.current.musicFiles, id: \.self) { Text($0) }
                        .onDelete { offsets in
                            let names = offsets.map { settings.current.musicFiles[$0] }
                            names.forEach { settings.removeMusic($0) }
                        }
                    Button("Aggiungi brani dai File") { pickMusic = true }
                } header: {
                    Text("Musica del tema")
                } footer: {
                    Text("I brani si alternano uno dopo l'altro: un brano diverso a ogni video. Scorri a sinistra su un brano per toglierlo.")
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
            .fileImporter(isPresented: $pickMusic,
                          allowedContentTypes: [.audio],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { settings.addMusic(urls: urls) }
            }
            .confirmationDialog("Eliminare questo tema?", isPresented: $confirmDelete) {
                Button("Elimina", role: .destructive) { settings.deleteCurrentTheme() }
            }
        }
    }
}
