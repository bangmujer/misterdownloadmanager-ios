import SwiftUI

/// Terabox downloader: paste a Terabox share link, list its files, and
/// download video/image files into the normal queue — no Terabox app
/// and no login. The share is resolved through Terabox's own anonymous
/// WAP API (see TeraboxSession); a link that needs a login, is
/// region-blocked, or has expired reports Terabox's own error
/// instead of a faked link. Download links expire quickly, so each
/// tap starts its download right away.
struct TeraboxView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    var initialLink: String = ""

    @State private var link = ""
    @State private var password = ""
    @State private var stack: [(title: String, files: [TeraboxFile])] = []
    @State private var session: TeraboxSession?
    @State private var busy = false
    @State private var message = ""
    @State private var downloading: Set<String> = []
    @State private var downloaded: Set<String> = []

    private var currentFiles: [TeraboxFile] { stack.last?.files ?? [] }
    private var currentTitle: String { stack.last?.title ?? "File" }

    var body: some View {
        NavigationStack {
            Form {
                Section("Link Terabox") {
                    TextField("https://www.terabox.com/sharing/link?surl=…", text: $link)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Kode ekstraksi (kalau linknya ber-password)", text: $password)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Cari file") { Task { await resolve() } }
                        .disabled(busy || link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Text("Tanpa login dan tanpa aplikasi Terabox. Video dan gambar masuk ke antrean Unduhan seperti biasa. Link yang butuh login, dibatasi wilayah, atau sudah kedaluwarsa akan gagal dengan pesan Terabox-nya — itu batasan Terabox, bukan bug download.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary) }
                Section {
                    if stack.isEmpty {
                        Text("Belum ada file. Tempel link Terabox di atas, lalu ketuk Cari file.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(currentFiles) { file in
                        HStack(spacing: 10) {
                            Image(systemName: icon(for: file))
                                .foregroundStyle(file.isDir ? .blue : .primary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.name).font(.subheadline).lineLimit(2)
                                if !file.isDir {
                                    Text(Self.sizeText(file.size)).font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Text("Folder").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if file.isDir {
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            } else if downloading.contains(file.id) {
                                ProgressView().controlSize(.small)
                            } else if downloaded.contains(file.id) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            } else {
                                Button("Unduh") { Task { await download(file) } }
                                    .buttonStyle(.bordered).controlSize(.small)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard file.isDir else { return }
                            Task { await openFolder(file) }
                        }
                    }
                } header: {
                    headerView
                }
            }
            .navigationTitle("Terabox")
            .scrollContentBackground(.hidden)
            .background(Color.mdmBackground)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Tutup") { dismiss() } }
                if stack.count > 1 {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Kembali") { _ = stack.popLast() }
                    }
                }
            }
            .onAppear {
                if link.isEmpty, !initialLink.isEmpty {
                    link = initialLink
                    if TeraboxSession.parseShareURL(initialLink) != nil {
                        Task { await resolve() }
                    }
                }
            }
        }
    }

    private var headerView: some View {
        HStack {
            Text("\(currentTitle) (\(currentFiles.count))")
            Spacer()
            if busy { ProgressView().controlSize(.small) }
        }
    }

    private func icon(for file: TeraboxFile) -> String {
        switch file.kind {
        case .folder: return "folder.fill"
        case .video: return "film"
        case .image: return "photo"
        case .audio: return "music.note"
        case .file: return "doc"
        }
    }

    static func sizeText(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "Ukuran tidak diketahui" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func resolve() async {
        busy = true
        defer { busy = false }
        message = ""
        downloaded.removeAll()
        let client = TeraboxSession(userAgent: store.settings.userAgent)
        do {
            let files = try await client.resolve(shareURL: link, password: password.isEmpty ? nil : password)
            session = client
            stack = [("File", files)]
            message = files.isEmpty ? "Linknya valid, tapi tidak ada file di dalamnya." : ""
        } catch {
            stack = []
            session = nil
            message = "Gagal: \(error.localizedDescription)"
        }
    }

    private func openFolder(_ folder: TeraboxFile) async {
        guard let client = session else { return }
        busy = true
        defer { busy = false }
        do {
            let files = try await client.list(dir: folder.path)
            stack.append((folder.name, files))
            message = files.isEmpty ? "Folder ini kosong." : ""
        } catch {
            message = "Gagal membuka folder: \(error.localizedDescription)"
        }
    }

    private func download(_ file: TeraboxFile) async {
        guard let client = session else { return }
        downloading.insert(file.id)
        defer { downloading.remove(file.id) }
        do {
            let url = try await client.downloadLink(for: file)
            _ = store.addItem(urlString: url.absoluteString, fileName: file.name, referer: link)
            downloaded.insert(file.id)
            message = "\"\(file.name)\" ditambahkan ke Unduhan dan langsung berjalan (link Terabox cepat kedaluwarsa)."
        } catch {
            message = "Gagal mengunduh \"\(file.name)\": \(error.localizedDescription)"
        }
    }
}
