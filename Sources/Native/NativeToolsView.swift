import SwiftUI

// MARK: - Log diagnostik native (slice 4)
//
// Cerminan MJRLogStore/MJRLog (Sources/Browser/DiagnosticLogView.swift,
// iOS): 300 baris terakhir di memori, bisa disalin. Bedanya: yang masuk
// ke sini baru log dari Files, AI, dan Tools native (NativeLog di bawah).
// Komponen download/host native (slice 2 + host) tidak memanggil MJRLog
// maupun NativeLog — mereka tidak memberi makan viewer ini sampai ada
// slice yang merutekan log mereka ke sini (lihat laporan slice 4).

final class NativeLogStore: ObservableObject, @unchecked Sendable {
    static let shared = NativeLogStore()
    @Published private(set) var lines: [String] = []
    private let lock = NSLock()
    private var buffer: [String] = []
    private let cap = 300

    func log(_ line: String) {
        print(line)
        lock.lock()
        buffer.append(line)
        if buffer.count > cap { buffer.removeFirst(buffer.count - cap) }
        let snapshot = buffer
        lock.unlock()
        if Thread.isMainThread {
            lines = snapshot
        } else {
            DispatchQueue.main.async { self.lines = snapshot }
        }
    }

    func clear() {
        lock.lock()
        buffer.removeAll()
        lock.unlock()
        if Thread.isMainThread {
            lines = []
        } else {
            DispatchQueue.main.async { self.lines = [] }
        }
    }
}

/// Satu panggilan untuk print (Console) + simpan (viewer Log Diagnostik).
func NativeLog(_ line: String) {
    NativeLogStore.shared.log(line)
}

// MARK: - Tools native (slice 4)
//
// Hub perkakas Mac native — pola MacToolsView (Catalyst, v1.1.20 Fase 8):
// sidebar kategori + grid kartu. Aturan yang sama: TANPA placeholder —
// kartu yang tampil hanya yang benar-benar jalan di target native.
// Yang jalan di slice ini: API Tester, Log Diagnostik, dan tiga perkakas
// file dari WQFileTools (Cari di Folder, File Terbesar, Cadangan).
// Yang belum (sisa, lihat laporan slice 4): Musik, Video Grabber,
// Terabox, YouTube, MEGA, Torrent, Kata Sandi, Berbagi Berkas, AdBlock &
// Ekstensi, Pengaturan, DevTools — semuanya butuh DownloadStore / sesi
// browser / tampilan iOS yang belum di-port.

struct NativeToolsView: View {
    @State private var selectedCategory: NativeToolCategory? = nil
    @State private var query = ""
    @State private var sheet: NativeToolSheet? = nil

    enum NativeToolCategory: String, CaseIterable, Identifiable {
        case file, developer
        var id: String { rawValue }
        var title: String {
            switch self {
            case .file: return "File"
            case .developer: return "Developer"
            }
        }
        var icon: String {
            switch self {
            case .file: return "folder"
            case .developer: return "laptopcomputer"
            }
        }
    }

    enum NativeToolDestination: Hashable {
        case apiTester, diagnosticLog
    }

    enum NativeToolSheet: String, Identifiable {
        case search, largest, backups
        var id: String { rawValue }
    }

    struct NativeToolCard: Identifiable {
        var id: String { title }
        var icon: String
        var accent: Color
        var title: String
        var subtitle: String
        var destination: NativeToolDestination?
        var sheet: NativeToolSheet?
        var category: NativeToolCategory
    }

    private var cards: [NativeToolCard] {
        [
            NativeToolCard(icon: "bolt.horizontal.circle", accent: .nativeAccent, title: "API Tester",
                subtitle: "Kirim & uji permintaan HTTP", destination: .apiTester, category: .developer),
            NativeToolCard(icon: "list.bullet.rectangle", accent: .orange, title: "Log Diagnostik",
                subtitle: "Baris log [AI]/[Tools] dari app native", destination: .diagnosticLog, category: .developer),
            NativeToolCard(icon: "magnifyingglass", accent: .nativeAccent, title: "Cari di Folder",
                subtitle: "Cari file berdasarkan nama di dalam Downloads", sheet: .search, category: .file),
            NativeToolCard(icon: "arrow.up.arrow.down", accent: .purple, title: "File Terbesar",
                subtitle: "File paling besar di dalam Downloads", sheet: .largest, category: .file),
            NativeToolCard(icon: "arrow.counterclockwise", accent: .green, title: "Cadangan",
                subtitle: "Cadangan otomatis sebelum hapus/timpa + Baru dihapus", sheet: .backups, category: .file),
        ]
    }

    private var shownCards: [NativeToolCard] {
        var list = cards
        if let cat = selectedCategory {
            list = list.filter { $0.category == cat }
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            list = list.filter {
                $0.title.localizedCaseInsensitiveContains(q)
                    || $0.subtitle.localizedCaseInsensitiveContains(q)
            }
        }
        return list
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selectedCategory) {
                Label("Semua", systemImage: "square.grid.2x2")
                    .tag(nil as NativeToolCategory?)
                Section("Kategori") {
                    ForEach(NativeToolCategory.allCases) { cat in
                        Label(cat.title, systemImage: cat.icon)
                            .tag(cat as NativeToolCategory?)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("Tools")
        } detail: {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        searchField
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                            ForEach(shownCards) { card in
                                cardView(card)
                            }
                        }
                        Text("Perkakas download (Musik, Video Grabber, Terabox, YouTube, MEGA, Torrent), Kata Sandi, Berbagi Berkas, dan AdBlock belum tersedia di app native — butuh DownloadStore dan sesi browser yang belum di-port.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(16)
                }
                .background(Color.nativeBackground)
                .navigationTitle(selectedCategory?.title ?? "Tools")
                .navigationDestination(for: NativeToolDestination.self) { dest in
                    switch dest {
                    case .apiTester: NativeApiTesterView()
                    case .diagnosticLog: NativeDiagnosticLogView()
                    }
                }
                .sheet(item: $sheet) { s in
                    sheetView(s)
                }
            }
        }
        .frame(minWidth: 800, minHeight: 550)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Cari perkakas...", text: $query)
                .textFieldStyle(.plain)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.nativeSurface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.nativeBorder, lineWidth: 1))
    }

    @ViewBuilder
    private func cardView(_ card: NativeToolCard) -> some View {
        let label = NativeToolCardLabel(card: card)
        if let dest = card.destination {
            NavigationLink(value: dest) { label }
                .buttonStyle(.plain)
        } else if let s = card.sheet {
            Button { sheet = s } label: { label }
                .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func sheetView(_ s: NativeToolSheet) -> some View {
        switch s {
        case .search:
            NativeToolSearchView()
                .frame(minWidth: 640, minHeight: 480)
        case .largest:
            NativeLargestFilesView(root: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0])
                .frame(minWidth: 640, minHeight: 480)
        case .backups:
            NativeBackupsView()
                .frame(minWidth: 640, minHeight: 480)
        }
    }
}

private struct NativeToolCardLabel: View {
    var card: NativeToolsView.NativeToolCard

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: card.icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(card.accent, in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                Text(card.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(card.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.nativeSurface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.nativeBorder, lineWidth: 1))
    }
}

// MARK: - Cari di Folder (bungkus wqSearch + kolom query)

private struct NativeToolSearchView: View {
    @State private var query = ""
    @State private var hits: [URL] = []
    @State private var searching = false
    @State private var done = false
    @Environment(\.dismiss) private var dismiss

    private var downloadsDir: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    TextField("Nama file yang dicari…", text: $query)
                        .textFieldStyle(.roundedBorder)
                    Button("Cari") { runSearch() }
                        .buttonStyle(.borderedProminent)
                        .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || searching)
                }
                if searching {
                    ProgressView("Mencari di Downloads…")
                } else if done && hits.isEmpty {
                    Text("Tidak ada file bernama \"\(query)\" di Downloads.")
                        .foregroundStyle(.secondary)
                } else {
                    List(hits, id: \.self) { url in
                        VStack(alignment: .leading) {
                            Text(url.lastPathComponent).lineLimit(1)
                            Text(url.path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .listStyle(.plain)
                }
                Spacer()
            }
            .padding(16)
            .navigationTitle("Cari di Folder")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Tutup") { dismiss() }
                }
            }
        }
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searching = true
        done = false
        hits = []
        Task {
            let found = await wqSearch(in: downloadsDir, matching: q)
            await MainActor.run {
                hits = found
                searching = false
                done = true
                NativeLog("[Tools] Cari \"\(q)\" di Downloads: \(found.count) hasil")
            }
        }
    }
}

// MARK: - Log Diagnostik

struct NativeDiagnosticLogView: View {
    @StateObject private var log = NativeLogStore.shared
    @State private var copied = false
    @State private var showingClearLog = false

    var body: some View {
        VStack(spacing: 0) {
            Text("Baris log dari Files, AI, dan Tools native. Log mesin download / host native belum masuk ke sini.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding()
            if log.lines.isEmpty {
                NativeEmptyState(title: "Belum ada log", systemImage: "list.bullet.rectangle",
                    subtitle: "Jalankan dulu sesuatu di My Files, AI, atau Tools, lalu kembali ke sini.")
            } else {
                List {
                    ForEach(log.lines.indices, id: \.self) { index in
                        Text(log.lines[index])
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                .listStyle(.plain)
            }
        }
        .background(Color.nativeBackground)
        .navigationTitle("Log Diagnostik")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                HStack {
                    Button(copied ? "Tersalin" : "Salin") {
                        NativePasteboard.copy(log.lines.joined(separator: "\n"))
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                    }
                    .disabled(log.lines.isEmpty)
                    Button("Hapus", role: .destructive) { showingClearLog = true }
                        .disabled(log.lines.isEmpty)
                }
            }
        }
        .confirmationDialog("Hapus semua log?", isPresented: $showingClearLog) {
            Button("Hapus", role: .destructive) { log.clear() }
            Button("Batal", role: .cancel) {}
        } message: {
            Text("Seluruh baris log diagnostik akan dihapus dan tidak bisa dikembalikan.")
        }
    }
}
