import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var settings: BoothSettings
    @Environment(\.dismiss) private var dismiss

    @State private var logoItem: PhotosPickerItem?
    @State private var pickMusic = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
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
                    Text("Per uno slow motion fluido usa 240 o 120 fps. Serve molta luce.")
                }

                Section("Logo / cornice") {
                    Picker("Overlay", selection: $settings.overlayMode) {
                        ForEach(OverlayMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    PhotosPicker("Scegli immagine (PNG trasparente)", selection: $logoItem, matching: .images)
                    if let img = settings.overlayImage {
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

                Section("Musica") {
                    Button(settings.musicName ?? "Scegli un brano dai File") { pickMusic = true }
                    if settings.musicURL != nil {
                        Button("Rimuovi musica", role: .destructive) { settings.removeMusic() }
                    }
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
            .fileImporter(isPresented: $pickMusic, allowedContentTypes: [.audio]) { result in
                if case .success(let url) = result { settings.setMusic(from: url) }
            }
        }
    }
}
