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
    @State private var page = CefPage(url: URL(string: "https://example.com"))
    @State private var addressText = "https://example.com"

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
            }
            .padding(8)

            Divider()

            CefWebView(page)
        }
        .navigationTitle(page.title)
        .frame(minWidth: 800, minHeight: 600)
    }

    private func navigate() {
        let raw = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let withScheme = raw.contains("://") ? raw : "https://" + raw
        guard let url = URL(string: withScheme) else { return }
        addressText = withScheme
        page.load(url)
    }
}
