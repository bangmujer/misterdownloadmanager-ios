import SwiftUI

/// MEGA downloader in Tools (v1.0.100): paste a public file or folder
/// link, resolve it (name + size, folder contents listed), download.
/// Files are decrypted on the fly (AES-128-CTR) and saved to
/// Downloads; partial downloads resume. Honest limits: public links
/// only (no account/login), folder downloads are one file at a time,
/// and MEGA's free quota can answer 509 — then the download stops
/// with a clear message and the partial file stays for resume.
struct MegaView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    @State private var link = ""
    @State private var files: [MegaNode] = []
    @State private var isFolder = false
    @State private var resolving = false
    @State private var note = ""
    @State private var progress: [String: Double] = [:]
    @State private var downloading: Set<String> = []
    @State private var downloaded: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Tempel link MEGA", text: $link)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    HStack {
                        Button("Periksa link") { resolve() }
                            .buttonStyle(.borderedProminent)
                            .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || resolving)
                        if resolving { ProgressView().controlSize(.small) }
                        Spacer()
                        Button("Tempel") {
                            if let pasted = UIPasteboard.general.string {
                                link = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                    }
                    Text("Link publik saja — file atau folder, tanpa login. Nama file dibaca dari linknya (terenkripsi ujung-ke-ujung), bukan dari halaman web.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
                }
                if !files.isEmpty {
                    Section(isFolder ? "Isi folder (\(files.count))" : "File") {
                        if isFolder && files.count > 1 {
                            Button("Unduh semua (\(files.count) file)") { downloadAll() }
                                .buttonStyle(.bordered)
                        }
                        ForEach(files) { node in
                            HStack(spacing: 10) {
                                Image(systemName: "doc.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 32, height: 32)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(node.path).font(.subheadline).lineLimit(2)
                                    Text(Self.sizeText(node.size)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if downloaded.contains(node.handle) {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                } else if downloading.contains(node.handle) {
                                    VStack(alignment: .trailing, spacing: 2) {
                                        ProgressView(value: progress[node.handle] ?? 0).frame(width: 60)
                                        Text("\(Int((progress[node.handle] ?? 0) * 100))%").font(.caption2).foregroundStyle(.secondary)
                                    }
                                } else {
                                    Button("Unduh") { download(node) }
                                        .buttonStyle(.bordered).controlSize(.small)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("MEGA")
            .scrollContentBackground(.hidden)
            .background(Color.mdmBackground)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Tutup") { dismiss() } }
            }
        }
    }

    static func sizeText(_ bytes: UInt64) -> String {
        if bytes >= 1_073_741_824 { return String(format: "%.2f GB", Double(bytes) / 1_073_741_824) }
        if bytes >= 1_048_576 { return String(format: "%.1f MB", Double(bytes) / 1_048_576) }
        if bytes >= 1_024 { return String(format: "%.0f KB", Double(bytes) / 1_024) }
        return "\(bytes) B"
    }

    private func resolve() {
        resolving = true
        note = ""
        files = []
        let linkText = link
        Task {
            do {
                let resolved = try await MegaClient.resolve(link: linkText)
                await MainActor.run {
                    isFolder = resolved.isFolder
                    files = resolved.files
                    note = resolved.files.isEmpty
                        ? "Link terbuka tapi tidak ada file yang bisa dibaca."
                        : resolved.isFolder ? "\(resolved.files.count) file ditemukan." : "File ditemukan."
                    resolving = false
                }
            } catch {
                await MainActor.run {
                    note = error.localizedDescription
                    resolving = false
                }
            }
        }
    }

    private func downloadAll() {
        for node in files where !downloading.contains(node.handle) && !downloaded.contains(node.handle) {
            download(node)
        }
    }

    private func download(_ node: MegaNode) {
        guard !downloading.contains(node.handle) else { return }
        downloading.insert(node.handle)
        let fileName = store.uniqueDownloadFileName(node.name)
        let dest = store.downloadsDir.appendingPathComponent(fileName)
        Task {
            do {
                let url = try await MegaClient.download(node: node, to: dest) { p in
                    Task { @MainActor in progress[node.handle] = p }
                }
                await MainActor.run {
                    store.registerCompletedFile(at: url, sourceURL: link, fileName: fileName)
                    downloaded.insert(node.handle)
                    downloading.remove(node.handle)
                    note = "Tersimpan di Downloads: \(fileName)"
                }
            } catch {
                await MainActor.run {
                    note = error.localizedDescription
                    downloading.remove(node.handle)
                }
            }
        }
    }
}
