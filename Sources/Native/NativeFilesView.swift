import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

// MARK: - My Files native (slice 4)
//
// Port MacFilesView (Catalyst, v1.1.20 Fase 6) + DownloadedFilesView /
// WQDirView (iOS) ke Mac native. Logika file dipakai lagi apa adanya dari
// Sources/Tools/WQFileTools.swift (WQSort, WQFavorites, WQBackups,
// WQRemoval, wqSortContents, wqSearch, wqLargestFiles, …) — file itu
// Foundation + CryptoKit + SQLite3 saja, tanpa UIKit.
// Yang ditulis ulang di sini (API iOS tidak ada di macOS):
// - lokasi Downloads = ~/Downloads (NativeDownloadIntake juga menyimpan
//   ke sana), bukan ~/Documents/Downloads seperti iOS;
// - impor file pakai NSOpenPanel (bukan .fileImporter / UIDocumentPicker);
// - toolbar placement macOS (.primaryAction), tanpa
//   .navigationBarTitleDisplayMode / .topBarLeading / .keyboardType;
// - ikon file dari NativeFileIcon (DownloadCategory di DownloadStore
//   tidak ada di target native);
// - "Impor sebagai userscript" TIDAK ada di sini: butuh BrowserExtension
//   + DownloadStore, itu urusan slice 3 (userscript) — lihat laporan slice.
// - Quick Look (.quickLookPreview) jalan di macOS 13+.

// MARK: - Lokasi

enum NativeFileLocation: String, CaseIterable, Identifiable {
    case downloads, documents, library, caches, tmp
    var id: String { rawValue }
    var label: String {
        switch self {
        case .downloads: return "Downloads"
        case .documents: return "Documents"
        case .library: return "Library"
        case .caches: return "Caches"
        case .tmp: return "tmp"
        }
    }
    var icon: String {
        switch self {
        case .downloads: return "arrow.down.circle"
        case .documents: return "doc"
        case .library: return "books.vertical"
        case .caches: return "externaldrive"
        case .tmp: return "folder"
        }
    }
    var url: URL {
        let fm = FileManager.default
        switch self {
        case .downloads:
            // Sama dengan NativeDownloadIntake: unduhan native mendarat
            // di ~/Downloads, bukan di folder app.
            return fm.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        case .documents:
            return fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        case .library:
            return fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        case .caches:
            return fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        case .tmp:
            return fm.temporaryDirectory
        }
    }
}

enum NativeFileSheet: Identifiable {
    case info(URL), text(URL), plist(URL), hex(URL), sqlite(URL)
    case backups, search(URL, String), largest(URL)
    var id: String {
        switch self {
        case .info(let u): return "info-\(u.path)"
        case .text(let u): return "text-\(u.path)"
        case .plist(let u): return "plist-\(u.path)"
        case .hex(let u): return "hex-\(u.path)"
        case .sqlite(let u): return "sqlite-\(u.path)"
        case .backups: return "backups"
        case .search(let u, let q): return "search-\(u.path)-\(q)"
        case .largest(let u): return "largest-\(u.path)"
        }
    }
}

/// State browser file — cerminan WQBrowserState (iOS) supaya perilaku
/// My Files sama: lokasi + path + urutan + seleksi + sheet + dialog.
@MainActor
final class NativeFileBrowserState: ObservableObject {
    @Published var path: [URL] = []
    @Published var location: NativeFileLocation = .downloads
    @Published var sort: WQSort = .name
    @Published var ascending = true
    @Published var searchText = ""
    @Published var selection = Set<URL>()
    @Published var moveItems: [URL]?
    @Published var previewURL: URL?
    @Published var sheet: NativeFileSheet?
    @Published var refreshTick = 0
    @Published var renameTarget: URL?
    @Published var renameText = ""
    @Published var pendingDelete: URL?
    @Published var pendingDeleteMany: [URL]?
    @Published var pendingExtract: URL?
    @Published var showCreateFolder = false
    @Published var newFolderName = ""
    @Published var notice: String?

    func bump() { refreshTick += 1 }
    func currentDir(root: URL) -> URL { path.last ?? root }

    func delete(_ url: URL) {
        WQBackups.backup(url)
        do {
            try WQRemoval.remove(url)
        } catch {
            let nsError = error as NSError
            var detail = "kode \(nsError.code)"
            if let path = nsError.userInfo[NSFilePathErrorKey] as? String, !path.isEmpty {
                detail += ", \(path)"
            }
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
                detail += ", penyebab: \(underlying.localizedDescription)"
            }
            notice = "Gagal menghapus \(url.lastPathComponent): \(error.localizedDescription) (\(detail))"
        }
        bump()
    }

    func dedupedURL(in dir: URL, name: String) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = dir.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let numbered = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            candidate = dir.appendingPathComponent(numbered)
            n += 1
        }
        return candidate
    }
}

// MARK: - Tampilan utama My Files

struct NativeFilesView: View {
    @StateObject private var browser = NativeFileBrowserState()

    var body: some View {
        NavigationSplitView {
            List(selection: locationSelection) {
                Section("Lokasi") {
                    ForEach(NativeFileLocation.allCases) { loc in
                        Label(loc.label, systemImage: loc.icon)
                            .tag(loc)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("My Files")
        } detail: {
            fileBrowser
                .onChange(of: browser.location) { _, _ in browser.path = [] }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 800, minHeight: 550)
    }

    private var locationSelection: Binding<NativeFileLocation?> {
        Binding(get: { browser.location }, set: { if let loc = $0 { browser.location = loc } })
    }

    private var fileBrowser: some View {
        NavigationStack(path: $browser.path) {
            NativeDirView(dir: browser.location.url, root: browser.location.url, browser: browser)
                .navigationDestination(for: URL.self) { dir in
                    NativeDirView(dir: dir, root: browser.location.url, browser: browser)
                }
        }
        .quickLookPreview($browser.previewURL)
        .sheet(item: $browser.sheet) { sheet in
            sheetView(sheet)
                .frame(minWidth: 700, minHeight: 500)
        }
        .alert("Ubah nama", isPresented: Binding(get: { browser.renameTarget != nil }, set: { if !$0 { browser.renameTarget = nil } })) {
            TextField("Nama baru", text: $browser.renameText)
            Button("Ubah") {
                if let old = browser.renameTarget, !browser.renameText.isEmpty {
                    let dest = old.deletingLastPathComponent().appendingPathComponent(browser.renameText)
                    if !FileManager.default.fileExists(atPath: dest.path) {
                        try? FileManager.default.moveItem(at: old, to: dest)
                        browser.bump()
                    }
                }
                browser.renameTarget = nil
            }
            Button("Batal", role: .cancel) { browser.renameTarget = nil }
        }
        .alert("Buat folder", isPresented: $browser.showCreateFolder) {
            TextField("Nama folder", text: $browser.newFolderName)
            Button("Buat") {
                if !browser.newFolderName.isEmpty {
                    let dir = browser.currentDir(root: browser.location.url).appendingPathComponent(browser.newFolderName, isDirectory: true)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    browser.bump()
                }
                browser.newFolderName = ""
            }
            Button("Batal", role: .cancel) { browser.newFolderName = "" }
        }
        .confirmationDialog(WQBackups.isEnabled ? "Hapus file ini? Salinannya dicadangkan dulu." : "Hapus file ini? File langsung dihapus permanen.", isPresented: Binding(get: { browser.pendingDelete != nil }, set: { if !$0 { browser.pendingDelete = nil } }), titleVisibility: .visible) {
            Button("Hapus", role: .destructive) {
                if let u = browser.pendingDelete { browser.delete(u) }
                browser.pendingDelete = nil
            }
            Button("Batal", role: .cancel) { browser.pendingDelete = nil }
        }
        .confirmationDialog(WQBackups.isEnabled ? "Hapus \(browser.pendingDeleteMany?.count ?? 0) item? Salinannya dicadangkan dulu." : "Hapus \(browser.pendingDeleteMany?.count ?? 0) item? File langsung dihapus permanen.", isPresented: Binding(get: { browser.pendingDeleteMany != nil }, set: { if !$0 { browser.pendingDeleteMany = nil } }), titleVisibility: .visible) {
            Button("Hapus semua", role: .destructive) {
                browser.pendingDeleteMany?.forEach { browser.delete($0) }
                browser.pendingDeleteMany = nil
                browser.selection.removeAll()
            }
            Button("Batal", role: .cancel) { browser.pendingDeleteMany = nil }
        }
        .confirmationDialog("Ekstrak ZIP ini ke folder baru?", isPresented: Binding(get: { browser.pendingExtract != nil }, set: { if !$0 { browser.pendingExtract = nil } }), titleVisibility: .visible) {
            Button("Ekstrak") {
                if let zip = browser.pendingExtract {
                    let dest = browser.dedupedURL(in: zip.deletingLastPathComponent(), name: zip.deletingPathExtension().lastPathComponent)
                    do {
                        try NativeZip.extract(zipURL: zip, to: dest)
                        browser.bump()
                    } catch {
                        browser.notice = "Gagal mengekstrak ZIP: \(error.localizedDescription)"
                    }
                }
                browser.pendingExtract = nil
            }
            Button("Batal", role: .cancel) { browser.pendingExtract = nil }
        }
        .alert("My Files", isPresented: Binding(get: { browser.notice != nil }, set: { if !$0 { browser.notice = nil } })) {
            Button("OK", role: .cancel) { browser.notice = nil }
        } message: { Text(browser.notice ?? "") }
        .environmentObject(browser)
    }

    @ViewBuilder
    private func sheetView(_ sheet: NativeFileSheet) -> some View {
        switch sheet {
        case .info(let u): NativeGetInfoView(url: u)
        case .text(let u): NativeTextEditorView(url: u)
        case .plist(let u): NativePlistEditorView(url: u)
        case .hex(let u): NativeHexEditorView(url: u)
        case .sqlite(let u): NativeSQLiteViewerView(url: u)
        case .backups: NativeBackupsView()
        case .search(let dir, let q): NativeSearchResultsView(root: dir, query: q)
        case .largest(let dir): NativeLargestFilesView(root: dir)
        }
    }
}

// MARK: - Daftar isi folder (port WQDirView)

struct NativeDirView: View {
    let dir: URL
    let root: URL
    @ObservedObject var browser: NativeFileBrowserState
    @State private var isEditing = false
    @State private var kindFilter: NativeKindFilter?

    private enum NativeKindFilter {
        case media, archive
        var extensions: Set<String> {
            switch self {
            case .media: return ["png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "bmp", "tiff", "mp4", "mov", "m4v", "mkv", "avi", "webm", "mp3", "m4a", "wav", "flac", "aac", "ogg"]
            case .archive: return ["zip", "ipa", "rar", "7z", "tar", "gz", "xz", "bz2"]
            }
        }
        func matches(_ url: URL) -> Bool {
            wqIsDirectory(url) || extensions.contains(url.pathExtension.lowercased())
        }
    }

    private var items: [URL] {
        _ = browser.refreshTick
        let contents = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey])) ?? []
        let searched = browser.searchText.isEmpty ? contents : contents.filter { $0.lastPathComponent.localizedCaseInsensitiveContains(browser.searchText) }
        let filtered = kindFilter.map { kind in searched.filter { kind.matches($0) } } ?? searched
        return wqSortContents(filtered, by: browser.sort, ascending: browser.ascending)
    }
    private var isRoot: Bool { dir == root }

    private var folderTotalBytes: Int64 {
        items.filter { !wqIsDirectory($0) }.reduce(0) { $0 + wqFileSize($1) }
    }

    private var freeSpaceBytes: Int64 {
        (try? FileManager.default.attributesOfFileSystem(forPath: dir.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    private var totalSpaceBytes: Int64 {
        (try? FileManager.default.attributesOfFileSystem(forPath: dir.path)[.systemSize] as? NSNumber)?.int64Value ?? 0
    }

    private var folderCount: Int {
        let contents = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return contents.filter { wqIsDirectory($0) }.count
    }

    /// Teks kepala diringkas ke properti sendiri: ternary + dua
    /// interpolasi di dalam Text(...) membuat Swift 6 tidak bisa
    /// type-check body dalam waktu wajar (native run #124, kedua arch).
    private var headerText: String {
        let free = nativeFormatBytes(freeSpaceBytes)
        if isRoot {
            return "\(folderCount) Folder • \(free) Tersedia"
        } else {
            return "\(items.count) Item • \(free) Tersedia"
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                Text(headerText)
                    .font(.subheadline).foregroundStyle(.secondary)
                if isRoot {
                    storageCard
                }
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Cari folder atau file…", text: $browser.searchText)
                        .autocorrectionDisabled()
                    if !browser.searchText.isEmpty {
                        Button { browser.searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Color.nativeSurfaceMuted, in: Capsule())
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        filterChip(icon: "arrow.down.circle.fill", title: "Unduhan", selected: browser.location == .downloads && kindFilter == nil) {
                            browser.location = .downloads
                            browser.path.removeAll()
                            kindFilter = nil
                        }
                        filterChip(icon: "doc.fill", title: "Dokumen", selected: browser.location == .documents && kindFilter == nil) {
                            browser.location = .documents
                            browser.path.removeAll()
                            kindFilter = nil
                        }
                        filterChip(icon: "photo.fill", title: "Media / Foto", selected: kindFilter == .media) {
                            kindFilter = kindFilter == .media ? nil : .media
                        }
                        filterChip(icon: "archivebox.fill", title: "Arsip (ZIP/IPA)", selected: kindFilter == .archive) {
                            kindFilter = kindFilter == .archive ? nil : .archive
                        }
                        filterChip(icon: "gearshape", title: "Library", selected: browser.location == .library && kindFilter == nil) {
                            browser.location = .library
                            browser.path.removeAll()
                            kindFilter = nil
                        }
                    }
                }
                if isRoot {
                    let favorites = WQFavorites.all()
                    if !favorites.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Favorit").font(.title3).fontWeight(.bold)
                            ForEach(favorites, id: \.self) { fav in
                                row(fav, isFavorite: true)
                            }
                        }
                    }
                }
                HStack {
                    Text("Semua File").font(.title3).fontWeight(.bold)
                    Spacer()
                    Menu {
                        Picker("Urutkan", selection: $browser.sort) {
                            ForEach(WQSort.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        Button(browser.ascending ? "Z ke A / Terbaru dulu" : "A ke Z / Terlama dulu") { browser.ascending.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.arrow.down").font(.caption)
                            Text("\(browser.sort.label) • \(browser.ascending ? "Menaik" : "Menurun")").font(.subheadline)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Color.nativeSurface, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.nativeBorder, lineWidth: 1))
                    }
                }
                if items.isEmpty {
                    NativeEmptyState(title: "Folder kosong", systemImage: "folder",
                        subtitle: "File hasil download dan file yang diimpor muncul di sini.")
                        .frame(maxWidth: .infinity)
                }
                ForEach(items, id: \.self) { url in
                    row(url, isFavorite: false)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
        .navigationTitle(isRoot ? "File Saya" : dir.lastPathComponent)
        .background(Color.nativeBackground)
        .safeAreaInset(edge: .top) {
            if !browser.path.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        NativeChip(title: browser.location.label, selected: false) { browser.path.removeAll() }
                        ForEach(browser.path.indices, id: \.self) { i in
                            NativeChip(title: browser.path[i].lastPathComponent, selected: i == browser.path.count - 1) {
                                browser.path = Array(browser.path.prefix(i + 1))
                            }
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                }
                .background(Color.nativeBackground)
            }
        }
        .onChange(of: isEditing) { _, editing in
            // Seleksi basi tidak boleh memblokir tap: keluar dari mode Edit
            // selalu membersihkannya.
            if !editing { browser.selection.removeAll() }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    withAnimation { isEditing.toggle() }
                } label: {
                    Text(isEditing ? "Selesai" : "Edit")
                        .font(.subheadline).fontWeight(.medium)
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button("Folder baru") { browser.showCreateFolder = true }
                    Button("Impor file…") { presentImporter() }
                } label: {
                    Image(systemName: "plus")
                }
                Menu {
                    if !browser.selection.isEmpty {
                        Section("Pilihan (\(browser.selection.count))") {
                            Button("Pindahkan…") {
                                browser.moveItems = Array(browser.selection)
                                browser.selection.removeAll()
                            }
                            Button("Kompres jadi ZIP") { compress(Array(browser.selection)) }
                            Button("Hapus", role: .destructive) { browser.pendingDeleteMany = Array(browser.selection) }
                        }
                        Divider()
                    }
                    Picker("Urutkan", selection: $browser.sort) {
                        ForEach(WQSort.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Button(browser.ascending ? "Z ke A / Terbaru dulu" : "A ke Z / Terlama dulu") { browser.ascending.toggle() }
                    Divider()
                    Button("Cari di dalam folder…") { browser.sheet = .search(dir, browser.searchText) }
                    Button("File terbesar") { browser.sheet = .largest(dir) }
                    Divider()
                    Button("Folder baru") { browser.showCreateFolder = true }
                    Button("Impor file…") { presentImporter() }
                    Divider()
                    Picker("Lokasi", selection: $browser.location) {
                        ForEach(NativeFileLocation.allCases) { Text($0.label).tag($0) }
                    }
                    Button("Cadangan & Baru dihapus") { browser.sheet = .backups }
                } label: {
                    Image(systemName: "ellipsis")
                }
            }
        }
        .onChange(of: browser.location) { _, _ in
            browser.path.removeAll()
            kindFilter = nil
        }
        .safeAreaInset(edge: .bottom) {
            if let moving = browser.moveItems {
                HStack {
                    Text("Pindahkan \(moving.count) item ke folder ini?")
                    Spacer()
                    Button("Pindahkan") { moveHere(moving, to: dir) }
                        .buttonStyle(.borderedProminent)
                    Button("Batal", role: .cancel) { browser.moveItems = nil }
                }
                .padding()
                .mjrGlassPanel()
            }
        }
    }

    private var storageCard: some View {
        let used = max(0, totalSpaceBytes - freeSpaceBytes)
        let fraction = totalSpaceBytes > 0 ? Double(used) / Double(totalSpaceBytes) : 0
        return VStack(alignment: .leading, spacing: 10) {
            Text("Penyimpanan Perangkat").font(.headline)
            Text("\(nativeFormatBytes(freeSpaceBytes)) Tersedia dari \(nativeFormatBytes(totalSpaceBytes))")
                .font(.subheadline).foregroundStyle(.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.nativeSurfaceMuted)
                    Capsule()
                        .fill(LinearGradient(colors: [Color.nativeAccent, Color.indigo], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(0, geo.size.width * fraction))
                }
            }
            .frame(height: 8)
            HStack {
                storageStat(label: "Total Folder", value: "\(folderCount)")
                Spacer()
                storageStat(label: "Ukuran", value: nativeFormatBytes(folderTotalBytes))
                Spacer()
                storageStat(label: "Bebas", value: nativeFormatBytes(freeSpaceBytes))
            }
        }
        .padding(16)
        .background(Color.nativeSurface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.nativeBorder, lineWidth: 1))
    }

    private func storageStat(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.headline).lineLimit(1)
        }
    }

    private func filterChip(icon: String, title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.subheadline)
                Text(title).font(.subheadline).fontWeight(selected ? .semibold : .regular)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(selected ? Color.nativeAccent : Color.nativeSurface, in: Capsule())
            .foregroundStyle(selected ? .white : Color.primary)
            .overlay(Capsule().strokeBorder(Color.nativeBorder.opacity(selected ? 0 : 1), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func row(_ url: URL, isFavorite: Bool) -> some View {
        let isDir = wqIsDirectory(url)
        return Group {
            if isDir {
                Button {
                    if isEditing {
                        if browser.selection.contains(url) { browser.selection.remove(url) }
                        else { browser.selection.insert(url) }
                    } else {
                        browser.path.append(url)
                    }
                } label: {
                    rowLabel(url, isDir: true)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    if isEditing {
                        if browser.selection.contains(url) { browser.selection.remove(url) }
                        else { browser.selection.insert(url) }
                    } else {
                        openDefault(url)
                    }
                } label: { rowLabel(url, isDir: false) }
                .buttonStyle(.plain)
            }
        }
        .contextMenu {
            if !isDir {
                Button("Buka sebagai Teks") { browser.sheet = .text(url) }
                Button("Buka sebagai Plist") { browser.sheet = .plist(url) }
                Button("Buka sebagai Hex") { browser.sheet = .hex(url) }
                Button("Buka sebagai SQLite") { browser.sheet = .sqlite(url) }
                Button("Pratinjau") { browser.previewURL = url }
            }
            Button("Info") { browser.sheet = .info(url) }
            Button(WQFavorites.contains(url) ? "Hapus dari Favorit" : "Tambah ke Favorit") {
                WQFavorites.toggle(url)
                browser.bump()
            }
            if !isDir {
                ShareLink(item: url) { Text("Bagikan") }
                Button("Duplikat") { duplicate(url) }
                Button("Kompres jadi ZIP") { compress([url]) }
                if NativeZip.isSupportedArchive(url.lastPathComponent) {
                    Button("Ekstrak di sini") { browser.pendingExtract = url }
                }
            }
            Button("Ubah nama") { browser.renameTarget = url; browser.renameText = url.lastPathComponent }
            Button("Hapus", role: .destructive) { browser.pendingDelete = url }
        }
    }

    private func rowLabel(_ url: URL, isDir: Bool) -> some View {
        let selected = browser.selection.contains(url)
        let icon = NativeFileIcon.forFile(url)
        return HStack(spacing: 12) {
            if isEditing {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .font(.title3)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.nativeSurfaceMuted)
                    .frame(width: 48, height: 48)
                if isDir {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(LinearGradient(colors: [Color.nativeAccent, Color.indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                } else {
                    Image(systemName: icon.systemImage)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(icon.color)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(url.lastPathComponent).font(.subheadline).fontWeight(.semibold).lineLimit(2)
                Text(rowMeta(url, isDir: isDir)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Menu {
                Button("Info") { browser.sheet = .info(url) }
                Button(WQFavorites.contains(url) ? "Hapus dari Favorit" : "Tambah ke Favorit") {
                    WQFavorites.toggle(url)
                    browser.bump()
                }
                if !isDir {
                    ShareLink(item: url) { Text("Bagikan") }
                    Button("Duplikat") { duplicate(url) }
                    Button("Kompres jadi ZIP") { compress([url]) }
                    if NativeZip.isSupportedArchive(url.lastPathComponent) {
                        Button("Ekstrak di sini") { browser.pendingExtract = url }
                    }
                }
                Button("Ubah nama") { browser.renameTarget = url; browser.renameText = url.lastPathComponent }
                Button("Hapus", role: .destructive) { browser.pendingDelete = url }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline).fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(Color.nativeSurfaceMuted, in: Circle())
            }
            .buttonStyle(.plain)
            if isDir {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            } else {
                Button { browser.previewURL = url } label: {
                    Image(systemName: "eye").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(selected && isEditing ? Color.nativeAccent.opacity(0.08) : Color.nativeSurface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(selected && isEditing ? Color.nativeAccent : Color.nativeBorder, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }

    private func rowMeta(_ url: URL, isDir: Bool) -> String {
        let date = modifiedLabel(url)
        if isDir {
            let count = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil))?.count ?? 0
            return "Folder • \(count) item • Diubah \(date)"
        }
        return "\(nativeFormatBytes(wqFileSize(url))) • Diubah \(date)"
    }

    private func modifiedLabel(_ url: URL) -> String {
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "Hari ini, \(time)" }
        if calendar.isDateInYesterday(date) { return "Kemarin, \(time)" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private func openDefault(_ url: URL) {
        switch url.pathExtension.lowercased() {
        case "plist": browser.sheet = .plist(url)
        case "db", "sqlite", "sqlite3": browser.sheet = .sqlite(url)
        case "txt", "md", "json", "js", "ts", "swift", "xml", "yaml", "yml", "toml", "ini", "css", "html", "csv", "log", "py", "sh", "c", "h", "m", "java", "kt", "go", "rs", "rb", "lua", "sql":
            browser.sheet = .text(url)
        case "zip": browser.pendingExtract = url
        default: browser.previewURL = url
        }
    }

    private func duplicate(_ url: URL) {
        let dest = browser.dedupedURL(in: url.deletingLastPathComponent(), name: url.lastPathComponent)
        try? FileManager.default.copyItem(at: url, to: dest)
        browser.bump()
    }

    private func compress(_ urls: [URL]) {
        guard let first = urls.first else { return }
        let dir = first.deletingLastPathComponent()
        let zipName = (urls.count == 1 ? first.deletingPathExtension().lastPathComponent : "Arsip") + ".zip"
        let dest = browser.dedupedURL(in: dir, name: zipName)
        do {
            try NativeZip.compress(urls, to: dest)
            browser.bump()
        } catch {
            browser.notice = "Gagal membuat ZIP: \(error.localizedDescription)"
        }
    }

    private func moveHere(_ items: [URL], to dir: URL) {
        var skipped = 0
        for item in items {
            let dest = dir.appendingPathComponent(item.lastPathComponent)
            if FileManager.default.fileExists(atPath: dest.path) { skipped += 1; continue }
            try? FileManager.default.moveItem(at: item, to: dest)
        }
        browser.moveItems = nil
        browser.bump()
        if skipped > 0 { browser.notice = "\(skipped) item dilewati karena namanya sudah ada di folder tujuan (tidak pernah ditimpa)." }
    }

    /// Impor file lewat NSOpenPanel (pengganti UIDocumentPicker /
    /// .fileImporter di iOS). Panel AppKit — tidak butuh akses
    /// security-scoped: app native tidak di-sandbox.
    private func presentImporter() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.begin { response in
            guard response == .OK else { return }
            let dir = browser.currentDir(root: browser.location.url)
            for url in panel.urls {
                let dest = browser.dedupedURL(in: dir, name: url.lastPathComponent)
                try? FileManager.default.copyItem(at: url, to: dest)
            }
            browser.bump()
        }
    }
}

/// Chip breadcrumb kecil (pengganti MJRChip di DesignSystem iOS).
private struct NativeChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(selected ? Color.nativeAccent : Color.nativeSurface, in: Capsule())
                .foregroundStyle(selected ? .white : Color.primary)
                .overlay(Capsule().strokeBorder(Color.nativeBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}
