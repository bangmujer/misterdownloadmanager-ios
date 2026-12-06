import CefSwiftUI
import SwiftUI

// Browser native slice 1: address bar + halaman CEF (satu halaman, tanpa
// tab bar — tab menyusul di slice 3). Model-driven: @State page, UI
// mengikat ke state-nya (title).
// Keterbatasan slice 1 (sengaja): address bar menampilkan URL yang terakhir
// dimuat/diketik, belum sinkron dengan URL hasil klik link di halaman
// (butuh delegate/page.url — slice 3). Tombol back/forward selalu aktif;
// CEF mengabaikan panggilan saat tidak ada riwayat ke arah itu.
struct NativeBrowserView: View {
    @State private var page = CefPage(url: URL(string: "https://example.com"), configuration: {
        // Menu klik-kanan lewat CefContextMenuHandler (CefKit): menu yang
        // dibangun Chromium diteruskan ke customize, item bawaan tetap ada.
        var configuration = CefPage.Configuration()
        configuration.contextMenu.customize { menu, target in
            // Item Inspect bawaan Chromium dihapus (judulnya ikut locale
            // sistem) lalu diganti satu item "Periksa elemen" — supaya
            // tidak ada dua item Inspect di menu yang sama.
            menu.remove(.inspectElement)
            menu.appendSection([
                CefContextMenu.Item("Periksa elemen") { page, target in
                    page.showDevTools(inspecting: target.location)
                },
            ])
        }
        return configuration
    }())
    @State private var addressText = "https://example.com"
    @State private var targetLanguage = NativeTranslator.targetLanguage
    @State private var isTranslated = false
    @State private var isTranslating = false
    @State private var translateError: String?
    @State private var showingExtensions = false
    @State private var showingWidevine = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: { page.goBack() }) {
                    Image(systemName: "chevron.left")
                }
                .help("Kembali")

                Button(action: { page.goForward() }) {
                    Image(systemName: "chevron.right")
                }
                .help("Maju")

                Button(action: { page.reload() }) {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Muat ulang")

                TextField("Cari atau masukkan alamat", text: $addressText, onCommit: navigate)
                    .textFieldStyle(.roundedBorder)

                Button("Buka", action: navigate)

                Divider()

                Menu {
                    ForEach(NativeTranslator.languages, id: \.code) { lang in
                        Button(lang.name) {
                            targetLanguage = lang.code
                            NativeTranslator.targetLanguage = lang.code
                        }
                    }
                } label: {
                    Image(systemName: "character.bubble")
                }
                .help("Bahasa terjemahan")

                Button(action: translateTapped) {
                    Image(systemName: isTranslated ? "arrow.uturn.backward" : "translate")
                }
                .help(isTranslated ? "Tampilkan teks asli" : "Terjemahkan halaman")
                .disabled(isTranslating)

                Button(action: { showingExtensions = true }) {
                    Image(systemName: "puzzlepiece.extension")
                }
                .help("Ekstensi")

                Button(action: { showingWidevine = true }) {
                    Image(systemName: "lock.shield")
                }
                .help("Widevine (DRM)")

                Button(action: { page.showDevTools() }) {
                    Image(systemName: "wrench.and.screwdriver")
                }
                .help("DevTools")
                .keyboardShortcut("i", modifiers: [.command, .option])
            }
            .padding(8)

            Divider()

            CefWebView(page)

            if isTranslating {
                Text("Menerjemahkan…").font(.caption).padding(4)
            } else if let error = translateError {
                Text(error).font(.caption).foregroundStyle(.red).padding(4)
            }
        }
        .navigationTitle(page.title)
        .frame(minWidth: 800, minHeight: 600)
        .sheet(isPresented: $showingExtensions) { NativeExtensionsView(page: page) }
        .sheet(isPresented: $showingWidevine) { NativeWidevineView() }
    }

    private func translateTapped() {
        Task {
            isTranslating = true
            translateError = nil
            do {
                if isTranslated {
                    try await NativeTranslator.restore(page: page)
                    isTranslated = false
                } else {
                    try await NativeTranslator.translate(page: page, to: targetLanguage)
                    isTranslated = true
                }
            } catch {
                translateError = error.localizedDescription
            }
            isTranslating = false
        }
    }

    private func navigate() {
        let raw = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let withScheme = raw.contains("://") ? raw : "https://" + raw
        guard let url = URL(string: withScheme) else { return }
        addressText = withScheme
        isTranslated = false
        translateError = nil
        page.load(url)
    }
}
