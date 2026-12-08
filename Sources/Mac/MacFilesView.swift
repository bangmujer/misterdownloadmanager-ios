import SwiftUI
import UniformTypeIdentifiers

/// Finder-inspired file manager for Mac (v1.1.20, Fase 6): a locations
/// sidebar (Downloads / Documents / Library / Caches / tmp) driving the
/// same WQBrowserState as DownloadedFilesView, so every existing capability
/// — text/plist/hex/SQLite editors, ZIP, backups, search, Quick Look —
/// works unchanged. Only the presentation is Mac-native: sidebar + folder
/// navigation instead of a bare stack.
struct MacFilesView: View {
    @EnvironmentObject var store: DownloadStore
    @StateObject private var browser = WQBrowserState()

    var body: some View {
        NavigationSplitView {
            List(selection: locationSelection) {
                Section("Lokasi") {
                    ForEach(WQLocation.allCases) { loc in
                        Label(loc.label, systemImage: locationIcon(loc))
                            .tag(loc)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("My Files")
        } detail: {
            fileBrowser
                .onChange(of: browser.location) { _ in browser.path = [] }
        }
        .navigationSplitViewStyle(.balanced)
    }

    private var locationSelection: Binding<WQLocation?> {
        Binding(get: { browser.location }, set: { if let loc = $0 { browser.location = loc } })
    }

    private func locationIcon(_ loc: WQLocation) -> String {
        switch loc {
        case .downloads: return "arrow.down.circle"
        case .documents: return "doc"
        case .library: return "books.vertical"
        case .caches: return "externaldrive"
        case .tmp: return "folder"
        }
    }

    /// The DownloadedFilesView experience, owned here so the locations
    /// sidebar can drive the same browser state (location + path).
    private var fileBrowser: some View {
        NavigationStack(path: $browser.path) {
            WQDirView(dir: browser.location.url, root: browser.location.url, browser: browser)
                .navigationDestination(for: URL.self) { dir in
                    WQDirView(dir: dir, root: browser.location.url, browser: browser)
                }
        }
        .quickLookPreview($browser.previewURL)
        .sheet(item: $browser.sheet) { sheet in
            Group {
            switch sheet {
            case .info(let u): WQGetInfoView(url: u)
            case .text(let u): WQTextEditorView(url: u)
            case .plist(let u): WQPlistEditorView(url: u)
            case .hex(let u): WQHexEditorView(url: u)
            case .sqlite(let u): WQSQLiteViewerView(url: u)
            case .backups: WQBackupsView()
            case .search(let dir, let q): WQSearchResultsView(root: dir, query: q)
            case .largest(let dir): WQLargestFilesView(root: dir)
            }
            }
            .mjrSheetGlass()
            .scrollContentBackground(.hidden)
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
                    if (try? ArchiveExtractor.extract(zipURL: zip, to: dest)) != nil { browser.bump() }
                    else { browser.notice = "Gagal mengekstrak ZIP." }
                }
                browser.pendingExtract = nil
            }
            Button("Batal", role: .cancel) { browser.pendingExtract = nil }
        }
        .alert("My Files", isPresented: Binding(get: { browser.notice != nil }, set: { if !$0 { browser.notice = nil } })) {
            Button("OK", role: .cancel) { browser.notice = nil }
        } message: { Text(browser.notice ?? "") }
        .fileImporter(isPresented: $browser.showImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            let dir = browser.currentDir(root: browser.location.url)
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let dest = browser.dedupedURL(in: dir, name: url.lastPathComponent)
                try? FileManager.default.copyItem(at: url, to: dest)
            }
            browser.bump()
        }
        .environmentObject(browser)
    }
}
