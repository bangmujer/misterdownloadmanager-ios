import CefSwiftUI
import SwiftUI

// Tab browser native (slice 3): satu CefPage per tab, seperti Chrome.
// Sebelum slice 3, NativeBrowserView hanya punya satu page tanpa tab bar.
// Satu tab = satu CefPage (punya riwayat, judul, favicon, dan state
// terjemahan sendiri); CefWebView(page:) tidak menutup page saat pindah
// tab — page yang tidak tampil tetap hidup dan bisa kembali ditampilkan.
@MainActor @Observable
final class NativeTab: Identifiable {
    let id = UUID()
    let page: CefPage

    // State terjemahan per tab (dulu global di NativeBrowserView — salah
    // kalau pindah tab: status tab lama kebawa ke tab baru).
    var isTranslated = false
    var isTranslating = false
    var translateError: String?

    init(url: URL?, configuration: CefPage.Configuration, delegate: CefPageDelegate?) {
        page = CefPage(url: url, configuration: configuration, delegate: delegate)
    }

    /// Bungkus page yang sudah dibuat Chromium (popup dari window.open /
    /// target=_blank) — jangan buat page baru untuknya.
    init(page: CefPage) {
        self.page = page
    }

    /// Judul untuk tab bar: judul halaman, kalau kosong host-nya, kalau
    /// tidak ada juga "Tab Baru".
    var displayTitle: String {
        if !page.title.isEmpty { return page.title }
        if let host = page.url?.host() { return host }
        return "Tab Baru"
    }
}

// Delegate CefPage untuk tab: popup (window.open / target=_blank) dibuka
// jadi tab baru; halaman yang ditutup CEF sendiri dihapus dari daftar.
// Bukan @MainActor: callback CEF bisa datang dari thread mana pun —
// teruskan ke manager lewat Task @MainActor. Page memegang delegate-nya
// secara weak (seperti WKWebView), jadi manager harus disimpan kuat oleh
// view (lihat NativeBrowserView.tabManager).
final class NativeTabDelegate: CefPageDelegate {
    weak var manager: NativeTabManager?

    func page(_ page: CefPage, didOpen popup: CefPage) {
        guard let manager else { return }
        Task { @MainActor in manager.addTab(page: popup) }
    }

    func pageDidClose(_ page: CefPage) {
        guard let manager else { return }
        Task { @MainActor in manager.removeClosedTab(page: page) }
    }
}

// Daftar tab + tab aktif. Dipakai view (NativeBrowserView) dan disiapkan
// untuk shortcut keyboard (Cmd+T/W, Cmd+Option+Panah — wiring shortcut
// itu urusan agent gestur+shortcut; method-nya sudah ada di sini).
@MainActor @Observable
final class NativeTabManager {
    static let homeURL = URL(string: "https://example.com")

    var tabs: [NativeTab] = []
    var selectedID: UUID?

    private let delegate = NativeTabDelegate()

    var selectedTab: NativeTab? {
        if let selectedID, let tab = tabs.first(where: { $0.id == selectedID }) { return tab }
        return tabs.first
    }

    init() {
        delegate.manager = self
        newTab()
    }

    // Konfigurasi yang sama untuk setiap tab baru: menu klik-kanan
    // "Periksa elemen" (seperti slice 1) + userscript yang aktif
    // (NativeUserScripts — timer bypass + script import user).
    static func makePageConfiguration() -> CefPage.Configuration {
        var configuration = CefPage.Configuration()
        configuration.userScripts = NativeUserScripts.shared.scriptsForNewTab()
        // Filter kosmetik (css-display-none Ghostery): selector iklan yang
        // relevan dengan host halaman disuntik sebagai stylesheet.
        configuration.userScripts += NativeCosmeticFilter.shared.scriptsForNewTab()
        // Rekam Forensik: bridge JS->native + hook script (lihat
        // NativeForensics.install).
        NativeForensics.install(into: &configuration)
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
    }

    /// Tab baru (halaman awal kalau url nil). Dipilih langsung kecuali
    /// select: false.
    @discardableResult
    func newTab(url: URL? = nil, select: Bool = true) -> NativeTab {
        // Daftarkan manager supaya filter kosmetik yang selesai dimuat
        // belakangan bisa menyuntik ke tab yang sudah terbuka.
        NativeCosmeticFilter.shared.register(manager: self)
        let tab = NativeTab(url: url ?? Self.homeURL, configuration: Self.makePageConfiguration(), delegate: delegate)
        tabs.append(tab)
        if select { selectedID = tab.id }
        return tab
    }

    /// Popup Chromium jadi tab baru dan langsung dipilih.
    func addTab(page: CefPage) {
        guard !tabs.contains(where: { $0.page === page }) else { return }
        let tab = NativeTab(page: page)
        tabs.append(tab)
        selectedID = tab.id
    }

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        selectedID = id
    }

    func selectTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        selectedID = tabs[index].id
    }

    func selectNextTab() {
        guard let current = tabs.firstIndex(where: { $0.id == selectedTab?.id }), !tabs.isEmpty else { return }
        selectedID = tabs[(current + 1) % tabs.count].id
    }

    func selectPreviousTab() {
        guard let current = tabs.firstIndex(where: { $0.id == selectedTab?.id }), !tabs.isEmpty else { return }
        selectedID = tabs[(current - 1 + tabs.count) % tabs.count].id
    }

    func closeSelectedTab() {
        if let id = selectedTab?.id { closeTab(id) }
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: index)
        // Tutup dulu di daftar, baru page-nya: delegate pageDidClose yang
        // menyusul (async) jadi no-op karena tab sudah tidak ada.
        tab.page.close()
        if tabs.isEmpty {
            // Jendela tetap terbuka dengan satu tab baru, seperti Chrome.
            newTab()
            return
        }
        if selectedID == id {
            // Pilih tetangga: tab yang tadinya di kanan, atau terakhir.
            selectedID = tabs[min(index, tabs.count - 1)].id
        }
    }

    /// Dipanggil delegate saat CEF menutup sebuah page sendiri (mis.
    /// window.close() dari halaman). Bukan dari closeTab: di sana tab
    /// sudah dihapus dari daftar sebelum page.close().
    func removeClosedTab(page: CefPage) {
        guard let index = tabs.firstIndex(where: { $0.page === page }) else { return }
        let wasSelected = tabs[index].id == selectedID
        tabs.remove(at: index)
        if tabs.isEmpty {
            newTab()
            return
        }
        if wasSelected {
            selectedID = tabs[min(index, tabs.count - 1)].id
        }
    }
}
