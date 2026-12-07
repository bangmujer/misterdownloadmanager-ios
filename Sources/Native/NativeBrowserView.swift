import CefSwiftUI
import SwiftUI

// Browser native slice 3: tab bar + satu CefPage per tab.
// Sebelum slice 3 hanya satu halaman tanpa tab bar (keterbatasan slice 1
// yang disengaja); address bar juga belum sinkron dengan URL hasil klik
// link di halaman. Sekarang: tab bar di atas toolbar, tiap tab punya
// CefPage sendiri (judul + favicon dari page-nya), address bar mengikuti
// tab aktif, tombol back/forward/reload bekerja di tab aktif.
// Pintasan keyboard native (Cmd+T/W tab, Cmd+R/L/[ ], Cmd+J unduhan,
// Cmd+Option+Panah pindah tab): ditempel di tombol toolbar yang sudah ada
// + tombol tersembunyi di .background body (lihat di bawah).
struct NativeBrowserView: View {
    @State private var tabManager = NativeTabManager()
    @State private var adBlock = NativeAdBlock.shared
    @State private var addressText = "https://example.com"
    // URL terakhir yang disinkronkan ke address bar — penjaga supaya
    // sinkronisasi URL halaman tidak menimpa teks yang sedang diketik.
    @State private var lastSyncedAddress = "https://example.com"
    @State private var targetLanguage = NativeTranslator.targetLanguage
    @State private var showingExtensions = false
    @State private var showingWidevine = false
    @State private var showingUserScripts = false
    // Slice 2: sheet tabel unduhan (tombol toolbar + Cmd+J).
    @State private var showingDownloads = false
    // Slice 4 — My Files, AI, Tools: dibuka sebagai sheet dari toolbar.
    @State private var showingFiles = false
    // Round 2 — Rekam Forensik: panel rekaman per host (toolbar + sheet).
    @State private var showingForensics = false
    @State private var showingAI = false
    @State private var showingTools = false
    @FocusState private var addressFocused: Bool

    private var selectedTab: NativeTab? { tabManager.selectedTab }
    private var selectedPage: CefPage? { selectedTab?.page }

    private var windowTitle: String {
        selectedTab?.displayTitle ?? "MJR Browser Native"
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar

            toolbar

            Divider()

            if let page = selectedPage {
                CefWebView(page)
            }

            if let tab = selectedTab, tab.isTranslating {
                Text("Menerjemahkan…").font(.caption).padding(4)
            } else if let tab = selectedTab, let error = tab.translateError {
                Text(error).font(.caption).foregroundStyle(.red).padding(4)
            }
        }
        .navigationTitle(windowTitle)
        .frame(minWidth: 800, minHeight: 600)
        // Cmd+L fokus ke kolom alamat + pintasan tab (Cmd+T/W,
        // Cmd+Option+Panah): tombol tersembunyi di background — tidak
        // mengubah toolbar yang sudah ada.
        .background {
            VStack {
                Button { addressFocused = true } label: { EmptyView() }.keyboardShortcut("l", modifiers: .command)
                Button { tabManager.newTab(); syncAddressBar() } label: { EmptyView() }.keyboardShortcut("t", modifiers: .command)
                Button { tabManager.closeSelectedTab() } label: { EmptyView() }.keyboardShortcut("w", modifiers: .command)
                Button { tabManager.selectNextTab() } label: { EmptyView() }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button { tabManager.selectPreviousTab() } label: { EmptyView() }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            }
        }
        .sheet(isPresented: $showingExtensions) {
            if let page = selectedPage { NativeExtensionsView(page: page) }
        }
        .sheet(isPresented: $showingWidevine) { NativeWidevineView() }
        .sheet(isPresented: $showingUserScripts) {
            NativeUserScriptsView(tabs: tabManager.tabs)
        }
        .sheet(isPresented: $showingForensics) { NativeForensicsView(tabManager: tabManager) }
        .sheet(isPresented: $showingDownloads) { NativeDownloadsView() }
        // Slice 4: sheet My Files / AI / Tools.
        .sheet(isPresented: $showingFiles) { NativeFilesView() }
        .sheet(isPresented: $showingAI) { NativeAIView() }
        .sheet(isPresented: $showingTools) { NativeToolsView() }
        .onChange(of: tabManager.selectedID) { _, _ in syncAddressBar() }
        .onChange(of: selectedPage?.url) { _, _ in syncAddressBarIfUntouched() }
    }

    // MARK: - Tab bar

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(tabManager.tabs) { tab in
                    tabButton(tab)
                }
                Button(action: {
                    tabManager.newTab()
                    syncAddressBar()
                }) {
                    Image(systemName: "plus")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help("Tab baru")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func tabButton(_ tab: NativeTab) -> some View {
        let selected = tab.id == tabManager.selectedID
        return HStack(spacing: 2) {
            // Dua tombol bersaudara (bukan bersarang): pilih tab dan tutup
            // tab — supaya tap tombol tutup tidak ikut memilih tab.
            Button(action: {
                tabManager.selectTab(tab.id)
                syncAddressBar()
            }) {
                HStack(spacing: 6) {
                    tabFavicon(tab)
                    Text(tab.displayTitle)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: 180, alignment: .leading)
            }
            .buttonStyle(.plain)
            Button(action: { tabManager.closeTab(tab.id) }) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help("Tutup tab")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(selected ? Color.accentColor.opacity(0.15) : Color(nsColor: .controlBackgroundColor).opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(selected ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1)
        )
    }

    private func tabFavicon(_ tab: NativeTab) -> some View {
        Group {
            if let favicon = tab.page.favicon {
                Image(nsImage: favicon)
                    .resizable()
                    .frame(width: 16, height: 16)
            } else {
                Image(systemName: "globe")
                    .frame(width: 16, height: 16)
            }
        }
    }

    // MARK: - Toolbar (tab aktif)

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button(action: { selectedPage?.goBack() }) {
                Image(systemName: "chevron.left")
            }
            .help("Kembali")
            .keyboardShortcut("[", modifiers: .command)
            .disabled(selectedPage?.canGoBack != true)

            Button(action: { selectedPage?.goForward() }) {
                Image(systemName: "chevron.right")
            }
            .help("Maju")
            .keyboardShortcut("]", modifiers: .command)
            .disabled(selectedPage?.canGoForward != true)

            Button(action: { selectedPage?.reload() }) {
                Image(systemName: "arrow.clockwise")
            }
            .help("Muat ulang")
            .keyboardShortcut("r", modifiers: .command)

            TextField("Cari atau masukkan alamat", text: $addressText, onCommit: navigate)
                .textFieldStyle(.roundedBorder)
                .focused($addressFocused)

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
                Image(systemName: selectedTab?.isTranslated == true ? "arrow.uturn.backward" : "translate")
            }
            .help(selectedTab?.isTranslated == true ? "Tampilkan teks asli" : "Terjemahkan halaman")
            .disabled(selectedTab?.isTranslating == true)

            Button(action: { showingExtensions = true }) {
                Image(systemName: "puzzlepiece.extension")
            }
            .help("Ekstensi")

            Button(action: { showingWidevine = true }) {
                Image(systemName: "lock.shield")
            }
            .help("Widevine (DRM)")

            Button(action: { showingUserScripts = true }) {
                Image(systemName: "curlybraces")
            }
            .help("Userscripts")

            Button(action: { adBlock.toggle() }) {
                Image(systemName: adBlock.isEnabled ? "shield.fill" : "shield")
            }
            .help(adBlock.isEnabled ? "AdBlock nyala — klik untuk matikan" : "AdBlock mati — klik untuk nyalakan")

            Button(action: { selectedPage?.showDevTools() }) {
                Image(systemName: "wrench.and.screwdriver")
            }
            .help("DevTools")
            .keyboardShortcut("i", modifiers: [.command, .option])

            Button(action: { showingForensics = true }) {
                Image(systemName: "magnifyingglass.circle")
            }
            .help("Rekam Forensik")

            Button(action: { showingDownloads = true }) {
                Image(systemName: "arrow.down.circle")
            }
            .help("Unduhan")
            .keyboardShortcut("j", modifiers: .command)

            Divider()

            // Slice 4: My Files, AI, Tools.
            Button(action: { showingFiles = true }) {
                Image(systemName: "folder")
            }
            .help("My Files")

            Button(action: { showingAI = true }) {
                Image(systemName: "sparkles")
            }
            .help("AI")

            Button(action: { showingTools = true }) {
                Image(systemName: "wrench")
            }
            .help("Tools")
        }
        .padding(8)
    }

    // MARK: - Aksi

    private func translateTapped() {
        guard let tab = selectedTab else { return }
        Task {
            tab.isTranslating = true
            tab.translateError = nil
            do {
                if tab.isTranslated {
                    try await NativeTranslator.restore(page: tab.page)
                    tab.isTranslated = false
                } else {
                    try await NativeTranslator.translate(page: tab.page, to: targetLanguage)
                    tab.isTranslated = true
                }
            } catch {
                tab.translateError = error.localizedDescription
            }
            tab.isTranslating = false
        }
    }

    private func navigate() {
        guard let tab = selectedTab else { return }
        let raw = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let withScheme = raw.contains("://") ? raw : "https://" + raw
        guard let url = URL(string: withScheme) else { return }
        addressText = withScheme
        lastSyncedAddress = withScheme
        tab.isTranslated = false
        tab.translateError = nil
        tab.page.load(url)
    }

    /// Sinkron penuh: address bar = URL tab aktif (saat pindah tab atau
    /// tab baru dibuat).
    private func syncAddressBar() {
        guard let url = selectedTab?.page.url else { return }
        addressText = url.absoluteString
        lastSyncedAddress = addressText
    }

    /// Sinkron saat halaman bernavigasi sendiri (klik link): hanya kalau
    /// user tidak sedang mengetik di address bar.
    private func syncAddressBarIfUntouched() {
        guard addressText == lastSyncedAddress else { return }
        syncAddressBar()
    }
}
