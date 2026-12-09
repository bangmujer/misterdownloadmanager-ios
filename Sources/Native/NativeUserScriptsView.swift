import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Sheet "Userscripts" (slice 3): kelola script import user + Lewati Timer
// bawaan. Perubahan berlaku untuk tab baru; tab yang sedang terbuka perlu
// dimuat ulang supaya script baru jalan.
struct NativeUserScriptsView: View {
    @ObservedObject var store = NativeUserScripts.shared
    /// Tab yang sedang terbuka saat sheet dibuka — perubahan diterapkan
    /// ke tab-tab ini (tab yang dibuat sesudahnya dapat script lewat
    /// konfigurasi saat dibuat).
    let tabs: [NativeTab]

    @State private var importError: String?
    @State private var pendingDeleteScript: NativeUserScripts.Entry?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Userscripts")
                .font(.title2.bold())
                .padding([.horizontal, .top])

            List {
                Section("Lewati Timer") {
                    Toggle("Lewati timer", isOn: Binding(
                        get: { store.timerBypassEnabled },
                        set: { store.timerBypassEnabled = $0; store.applyToTabs(tabs) }))
                    Picker("Mode", selection: Binding(
                        get: { store.timerBypassMode },
                        set: { store.timerBypassMode = $0; store.applyToTabs(tabs) })) {
                        ForEach(NativeUserScripts.TimerBypassMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    Toggle("Otomatis klik Get Link", isOn: Binding(
                        get: { store.timerBypassAutoGetLink },
                        set: { store.timerBypassAutoGetLink = $0; store.applyToTabs(tabs) }))
                    Text("Mempercepat hitung mundur di halaman download. Sama seperti di iOS.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Auto Normal Inspeksi") {
                    Toggle("Isi otomatis inspeksi", isOn: Binding(
                        get: { store.autoNormalEnabled },
                        set: { store.autoNormalEnabled = $0; store.applyToTabs(tabs) }))
                    Text("Memilih opsi Normal, mengisi angka rutin, dan menampilkan pilihan 24/25 untuk suhu ruangan - hanya di halaman inspeksi (10.128.4.218). Sama seperti di iOS.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Script Saya") {
                    if store.entries.isEmpty {
                        Text("Belum ada script. Impor file .user.js atau .js.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.entries) { entry in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .lineLimit(1)
                                Text(entry.matches.isEmpty ? "Semua halaman" : entry.matches.joined(separator: ", "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { entry.enabled },
                                set: { store.setEnabled(entry, enabled: $0); store.applyToTabs(tabs) }))
                                .labelsHidden()
                        }
                        .contextMenu {
                            Button("Hapus", role: .destructive) {
                                pendingDeleteScript = entry
                            }
                        }
                        .confirmationDialog("Hapus script ini?", isPresented: Binding(get: { pendingDeleteScript != nil }, set: { if !$0 { pendingDeleteScript = nil } }), presenting: pendingDeleteScript) { entry in
                            Button("Hapus", role: .destructive) {
                                store.deleteScript(entry)
                                store.applyToTabs(tabs)
                            }
                            Button("Batal", role: .cancel) {}
                        } message: { entry in
                            Text("Script \"\(entry.name)\" akan dihapus dan berhenti berjalan di halaman yang cocok.")
                        }
                    }
                }

                Section {
                    Button("Impor Script…") { importTapped() }
                    Button("Buka Folder Script") {
                        NSWorkspace.shared.open(NativeUserScripts.scriptsDirectory)
                    }
                    if let importError {
                        Text(importError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } footer: {
                    Text("Script berlaku untuk tab baru; tab yang sedang terbuka perlu dimuat ulang. Script dimatikan/dihapus juga perlu muat ulang.")
                }
            }
            .listStyle(.inset)

            HStack {
                Spacer()
                Button("Selesai") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(minWidth: 520, minHeight: 420)
    }

    private func importTapped() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType.javaScript]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Pilih file userscript (.user.js atau .js)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.importScript(from: url)
            store.applyToTabs(tabs)
            importError = nil
        } catch {
            importError = error.localizedDescription
        }
    }
}
