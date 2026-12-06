import SwiftUI

/// Professional download center for Mac (v1.1.20, Fase 5): compact table
/// rows instead of oversized mobile cards, status filter, search, sorting,
/// selection + detail pane reusing DownloadDetailView, and a context menu
/// with the real actions. All actions call the shared DownloadStore —
/// no download logic lives here.
struct MacDownloadsView: View {
    @EnvironmentObject var store: DownloadStore
    @State private var filter: MacDownloadFilter = .all
    @State private var query = ""
    @State private var sort: MacDownloadSort = .newest
    @State private var selectedID: UUID?

    enum MacDownloadFilter: String, CaseIterable, Identifiable {
        case all, active, queued, paused, completed, failed
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "Semua"
            case .active: return "Aktif"
            case .queued: return "Antre"
            case .paused: return "Jeda"
            case .completed: return "Selesai"
            case .failed: return "Gagal"
            }
        }
    }

    enum MacDownloadSort: String, CaseIterable, Identifiable {
        case newest, oldest, name, largest
        var id: String { rawValue }
        var title: String {
            switch self {
            case .newest: return "Terbaru"
            case .oldest: return "Terlama"
            case .name: return "Nama A–Z"
            case .largest: return "Terbesar"
            }
        }
    }

    private var filteredItems: [DownloadItem] {
        var list = store.items
        switch filter {
        case .all: break
        case .active: list = list.filter { $0.state == .downloading || $0.state == .verifying }
        case .queued: list = list.filter { $0.state == .queued }
        case .paused: list = list.filter { $0.state == .paused }
        case .completed: list = list.filter { $0.state == .completed }
        case .failed: list = list.filter { $0.state == .failed }
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            list = list.filter {
                $0.fileName.localizedCaseInsensitiveContains(q)
                    || $0.url.localizedCaseInsensitiveContains(q)
                    || ($0.site ?? "").localizedCaseInsensitiveContains(q)
            }
        }
        switch sort {
        case .newest: list.sort { $0.createdAt > $1.createdAt }
        case .oldest: list.sort { $0.createdAt < $1.createdAt }
        case .name: list.sort { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
        case .largest: list.sort { ($0.totalBytes ?? 0) > ($1.totalBytes ?? 0) }
        }
        return list
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                filterBar
                Divider()
                List(selection: $selectedID) {
                    ForEach(filteredItems) { item in
                        MacDownloadTableRow(item: item)
                            .tag(item.id)
                            .contextMenu { rowMenu(item) }
                    }
                }
                .listStyle(.plain)
            }
            .navigationTitle("Unduhan")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Jeda Semua") { store.pauseAll() }
                    Button("Lanjutkan Semua") { store.startAll() }
                }
            }
        } detail: {
            if let id = selectedID, let item = store.item(id) {
                DownloadDetailView(item: item)
            } else {
                ZStack {
                    Color.mdmBackground.ignoresSafeArea()
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 48))
                            .foregroundStyle(.secondary)
                        Text("Pilih download")
                            .font(.title3.weight(.semibold))
                        Text("Pilih salah satu unduhan di daftar untuk melihat detailnya.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                    .padding()
                }
            }
        }
    }

    private var filterBar: some View {
        VStack(spacing: 8) {
            Picker("Filter", selection: $filter) {
                ForEach(MacDownloadFilter.allCases) { f in
                    Text(f.title).tag(f)
                }
            }
            .pickerStyle(.segmented)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Cari unduhan…", text: $query)
                    .textFieldStyle(.plain)
                Menu {
                    Picker("Urutkan", selection: $sort) {
                        ForEach(MacDownloadSort.allCases) { s in
                            Text(s.title).tag(s)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.mdmSurfaceMuted, in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(10)
    }

    @ViewBuilder
    private func rowMenu(_ item: DownloadItem) -> some View {
        if item.state == .downloading {
            Button("Jeda") { store.pause(id: item.id) }
        }
        if item.state != .downloading && item.state != .completed {
            Button("Mulai / Lanjutkan") { store.start(id: item.id) }
        }
        if item.state == .failed {
            Button("Coba lagi") { store.retry(id: item.id) }
        }
        Divider()
        Button("Buka File") { openFile(item) }
            .disabled(!fileExists(item))
        Button("Tampilkan di Finder") { showInFinder() }
        Divider()
        Button("Hapus", role: .destructive) { store.remove(id: item.id) }
    }

    private func fileURL(_ item: DownloadItem) -> URL {
        store.downloadsDir.appendingPathComponent(item.fileName)
    }

    private func fileExists(_ item: DownloadItem) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(item).path)
    }

    private func openFile(_ item: DownloadItem) {
        UIApplication.shared.open(fileURL(item))
    }

    private func showInFinder() {
        UIApplication.shared.open(store.downloadsDir)
    }
}

/// One compact download row (Mac table style): state icon, name + host/size,
/// progress % + speed/status, and a thin progress bar. No card, no badge.
struct MacDownloadTableRow: View {
    var item: DownloadItem

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: stateIcon)
                .foregroundStyle(stateColor)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.fileName)
                    .font(.subheadline)
                    .lineLimit(1)
                Text("\(item.host.isEmpty ? (item.site ?? "—") : item.host) • \(item.totalBytes.map { formatBytes($0) } ?? "Unknown size")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(Int(item.progress * 100))%")
                    .font(.caption.monospacedDigit())
                Text(item.state == .downloading ? formatSpeed(item.speedBytesPerSec) : item.state.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 72, alignment: .trailing)
            MDMProgressBar(progress: item.progress, segments: item.segments, totalBytes: item.totalBytes, failed: item.state == .failed)
                .frame(width: 110)
        }
        .padding(.vertical, 4)
    }

    private var stateIcon: String {
        switch item.state {
        case .downloading: return "arrow.down.circle.fill"
        case .verifying: return "checkmark.shield.fill"
        case .queued: return "clock"
        case .paused: return "pause.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        }
    }

    private var stateColor: Color {
        switch item.state {
        case .downloading: return .mdmAccent
        case .verifying: return .mdmAccent2
        case .queued: return .secondary
        case .paused: return .mdmWarning
        case .completed: return .mdmSuccess
        case .failed: return .mdmError
        }
    }
}
