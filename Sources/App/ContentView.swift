import SwiftUI
import UniformTypeIdentifiers

/// Bottom tab bar (like the reference browser app): Downloads,
/// Browser, AI chat, My Files, Tools. Settings and API Tester live
/// inside Tools (Paket B, Fase 4).
enum AppTab: Hashable {
    case downloads, browser, ai, files, tools
}

/// Lebar kapsul tab bar kustom, diukur lewat PreferenceKey supaya
/// posisi jari saat scrub bisa dipetakan ke segmen tab (v1.2.34).
private struct TabBarWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Pelacak segmen scrub (v1.2.41): @State biasa yang dibaca di
/// onEnded gesture bisa basi — closure gesture menangkap nilai saat
/// gesture dimulai, jadi di 1.2.39/1.2.40 highlight-nya pindah tapi
/// tab tidak pernah pindah saat jari diangkat. Class ini dipegang
/// @StateObject supaya identitasnya stabil antar render; onChanged
/// menulis segmen terakhir, onEnded membacanya dalam keadaan segar.
/// Tidak @Published: layar digambar dari scrubTab @State, tracker ini
/// hanya sumber commit.
private final class ScrubTabTracker: ObservableObject {
    var lastTab: AppTab?
}

/// Tinggi layout chrome bawah Bening (v1.2.42): isi safeAreaInset
/// (mini player + baris kapsul/disc + padding) diukur lewat
/// PreferenceKey supaya clearance konten bawah dihitung dari angka
/// terukur, bukan tebakan — otomatis kalau tingginya berubah
/// (mis. mini player muncul/hilang).
private struct BottomChromeHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Jarak bersih yang harus dijaga kontrol bawah di dalam aplikasi
/// dari dasar safe area supaya tidak tertutup kapsul tab bar Bening
/// (v1.2.42): tinggi chrome terukur dikurangi penurunan visual 12pt
/// + celah 8pt. Nol di Reguler (TabView sistem yang mengatur) dan
/// di iPad/Mac.
struct MJRBottomChromeClearanceKey: EnvironmentKey {
    static var defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var mjrBottomChromeClearance: CGFloat {
        get { self[MJRBottomChromeClearanceKey.self] }
        set { self[MJRBottomChromeClearanceKey.self] = newValue }
    }
}

/// Tinggi layout chrome bawah Bening mentah (v1.2.44): dipakai
/// BrowserView untuk menurunkan pil saat tab bar disembunyikan
/// (drop = tinggi ini, supaya pil duduk di tepi bawah seperti
/// tanpa tab bar). Nol di luar cabang Bening. Dipisah dari
/// clearance di atas (yang sudah dikurangi offset + celah) karena
/// drop butuh tinggi layout penuhnya.
struct MJRBottomChromeHeightKey: EnvironmentKey {
    static var defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var mjrBottomChromeHeight: CGFloat {
        get { self[MJRBottomChromeHeightKey.self] }
        set { self[MJRBottomChromeHeightKey.self] = newValue }
    }
}

struct ContentView: View {
    @EnvironmentObject var store: DownloadStore
    @StateObject private var player = MediaPlayer()
    @Environment(\.mjrScale) var scale
    // v1.1.19: di Mac, tab awal adalah Browser (mock) — bukan Downloads.
    @State private var selectedTab: AppTab = MacSupport.isMac ? .browser : .downloads
    @State private var showingAdd = false
    @State private var showingGrabber = false
    @State private var showingTorrent = false
    @State private var showingSettings = false
    @State private var addURLPreset = ""
    @State private var confirmDelete: DownloadItem?
    @State private var confirmDeleteMany: Set<UUID>?
    @State private var downloadSelection = Set<UUID>()
    @State private var downloadPath: [UUID] = []
    // iPad/Mac (v1.1.9): unduhan yang dipilih untuk kolom detail
    // di NavigationSplitView (bukan push seperti di iPhone).
    @State private var selectedDownloadID: UUID?
    // Edit mode is owned here as plain state: @Environment(\.editMode)
    // read in this ancestor struct never reflected the EditButton
    // toggle below the NavigationStack (the .191/.192 bug — the
    // toolbar showed active while the rows still navigated to the
    // detail). A custom toggle keeps the button and the rows in the
    // same source of truth.
    @State private var downloadEditing = false
    private var isDownloadEditing: Bool { downloadEditing }
    /// Namespace gelembung seleksi tab bar kustom (v1.2.33): pil
    /// seleksi menggeser antar tab lewat matchedGeometryEffect.
    @Namespace private var tabSelectionNamespace
    /// Scrub tab bar kustom (v1.2.34): tekan lama lalu geser kiri/
    /// kanan seperti TabView sistem — lensa kaca mengikuti jari,
    /// gelembung berpindah antar segmen, tab baru dipilih saat jari
    /// diangkat. Hanya mode Bening; Reguler memakai efek bawaan
    /// TabView sistem.
    @State private var scrubbing = false
    @State private var scrubTab: AppTab?
    @State private var scrubX: CGFloat = 0
    @State private var tabBarWidth: CGFloat = 0
    /// Sumber commit scrub yang segar (v1.2.41, lihat ScrubTabTracker).
    @StateObject private var scrubTracker = ScrubTabTracker()
    /// Tinggi layout chrome bawah Bening, terukur (v1.2.42). Sinyal
    /// scroll tab Browser dibaca dari flag store (tabBarHiddenByScroll)
    /// yang ditulis BrowserView — bukan @State di sini, supaya tidak
    /// mengubah init BrowserView yang dipakai juga shell Mac.
    @State private var bottomChromeHeight: CGFloat = 0

    /// Tab bar disembunyikan (v1.2.42): hanya iPhone + tab Browser
    /// + opsi nyala + halaman sedang di-scroll ke bawah (sinyal yang
    /// sama dengan pil chrome yang menciut). Di tab lain dan saat
    /// opsi mati, tab bar selalu tampil.
    private var hideTabBar: Bool {
        store.browserSettings.autoHideTabBarOnScroll && selectedTab == .browser && store.tabBarHiddenByScroll
    }

    /// Clearance bawah untuk kontrol di dalam aplikasi (v1.2.42):
    /// tinggi chrome Bening terukur dikurangi penurunan visual 12pt
    /// (offset tidak masuk hitungan layout) + celah 8pt. Nol di
    /// Reguler — TabView sistem menata kontennya sendiri.
    private var bottomChromeClearance: CGFloat {
        store.browserSettings.glassStyle == .clear ? max(0, bottomChromeHeight - 12) + 8 : 0
    }

    /// Segmen yang sedang disorot gelembung: saat scrub, segmen di
    /// bawah jari; kalau tidak, tab yang terpilih.
    private var bubbleTab: AppTab { scrubbing ? (scrubTab ?? selectedTab) : selectedTab }

    var body: some View {
        Group {
            if MacSupport.isMac {
                // macOS (Catalyst, v1.1.20): unified app shell — Browser
                // tab is the full-window Floating Chrome browser, other
                // tabs use the Mac sidebar + detail shell. iPad keeps
                // MJRSidebar, iPhone keeps the tab bar.
                MacAppShell(selectedTab: $selectedTab)
                    .safeAreaInset(edge: .bottom) { MiniPlayerView() }
            } else if UIDevice.current.userInterfaceIdiom == .pad {
                // iPad (v1.1.9): sidebar berseksi (bukan daftar datar)
                // dengan badge; detail Unduhan dua kolom (list + detail).
                NavigationSplitView {
                    MJRSidebar(selectedTab: $selectedTab)
                } detail: {
                    detailView(for: selectedTab)
                        .safeAreaInset(edge: .bottom) { MiniPlayerView() }
                }
            } else if store.browserSettings.glassStyle == .clear {
                // v1.2.33: tab bar kustom gaya Swifgram untuk pilihan
                // Bening — empat tab dalam satu kapsul kaca bening +
                // tombol Tools terpisah sendiri di kanan (cakram kaca),
                // seperti tombol search di Swifgram. Gelembung seleksi
                // menggeser antar tab (matchedGeometryEffect di
                // tabBarButton), jadi mode Bening pun punya morph/
                // gelembung seperti TabView sistem. Kelima tab tetap
                // terpasang (AnyView + opacity 0 + tanpa hit-test saat
                // tidak aktif, perbaikan crash v1.2.31) supaya state
                // tiap tab — termasuk WebView browser — tidak hancur
                // tiap pindah tab. Inset konten tetap lewat
                // safeAreaInset, chrome browser mengukur dari frame
                // terukur, jadi geometri lift tidak berubah.
                ZStack {
                    AnyView(detailView(for: .downloads))
                        .opacity(selectedTab == .downloads ? 1 : 0)
                        .allowsHitTesting(selectedTab == .downloads)
                        .disabled(selectedTab != .downloads)
                    AnyView(detailView(for: .browser))
                        .opacity(selectedTab == .browser ? 1 : 0)
                        .allowsHitTesting(selectedTab == .browser)
                        .disabled(selectedTab != .browser)
                    AnyView(detailView(for: .ai))
                        .opacity(selectedTab == .ai ? 1 : 0)
                        .allowsHitTesting(selectedTab == .ai)
                        .disabled(selectedTab != .ai)
                    AnyView(detailView(for: .files))
                        .opacity(selectedTab == .files ? 1 : 0)
                        .allowsHitTesting(selectedTab == .files)
                        .disabled(selectedTab != .files)
                    AnyView(detailView(for: .tools))
                        .opacity(selectedTab == .tools ? 1 : 0)
                        .allowsHitTesting(selectedTab == .tools)
                        .disabled(selectedTab != .tools)
                }
                // Clearance terukur untuk kontrol bawah di dalam
                // aplikasi (v1.2.42): detail view membacanya lewat
                // environment, dock Unduhan memakainya langsung.
                .environment(\.mjrBottomChromeClearance, bottomChromeClearance)
                // Tinggi layout mentah untuk drop pil (v1.2.44).
                .environment(\.mjrBottomChromeHeight, bottomChromeHeight)
                .safeAreaInset(edge: .bottom) {
                    // v1.2.43: AnyView di sini (pola perbaikan crash
                    // v1.2.31) — isi inset Bening (GeometryReader
                    // ukur tinggi + preference + kapsul/disc + scrub)
                    // yang menempel langsung di rantai modifier ZStack
                    // membuat tipe generik body terlalu dalam: resolusi
                    // metadata Swift berekursi sampai meluap stack
                    // (log crash 1.2.42: decodeMangledType berulang,
                    // EXC_BAD_ACCESS di stack guard, <1 detik setelah
                    // launch — persis crash v1.2.30). AnyView memecah
                    // komputasi metadata itu jadi bagian-bagian yang
                    // lebih kecil; perilaku dan preference tidak berubah.
                    AnyView(
                        VStack(spacing: 0) {
                        MiniPlayerView()
                            .padding(.bottom, player.current == nil ? 0 : 8)
                        // v1.2.43: AnyView kedua (pola yang sama) —
                        // baris kapsul/disc + scrub adalah bagian
                        // terdalam pohon inset; dibungkus supaya
                        // metadata VStack di atasnya tetap dangkal.
                        AnyView(
                            HStack(spacing: 10) {
                                customTabBar
                                toolsDiscButton
                            }
                        )
                        // v1.2.34 + v1.2.37, khusus Bening: bar
                        // diturunkan total 12pt (offset visual saja;
                        // tinggi inset tidak berubah, jadi clearance
                        // konten di atasnya tetap seperti semula).
                        // v1.2.42: saat opsi sembunyikan-tab-bar nyala
                        // dan halaman di-scroll ke bawah, bar meluncur
                        // turun + memudar (pola yang sama dengan pil
                        // chrome yang menciut); layout inset tidak
                        // berubah supaya konten tidak melompat, dan
                        // ketukan dimatikan selama tersembunyi.
                        .offset(y: hideTabBar ? 200 : 12)
                        .opacity(hideTabBar ? 0 : 1)
                        .allowsHitTesting(!hideTabBar)
                        .animation(.spring(response: 0.5, dampingFraction: 0.9), value: hideTabBar)
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 2)
                    // v1.2.42: ukur tinggi layout chrome bawah ini
                    // (pola yang sama dengan TabBarWidthKey).
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(key: BottomChromeHeightKey.self, value: proxy.size.height)
                        }
                    )
                    .onPreferenceChange(BottomChromeHeightKey.self) { bottomChromeHeight = $0 }
                    )
                }
            } else {
                // The system tab bar: on iOS 26 it renders as the floating
                // liquid-glass pill, and long-press-drag scrubs the glass
                // selection bubble along it (the effect in the Telegram
                // video). The custom pill could not morph like that, and the
                // "ghost capsule" was only ever the hidden system bar drawing
                // behind it — with the bar visible and holding the tab items
                // there is no ghost, and tab content is inset above it natively.
                TabView(selection: $selectedTab) {
                    // v1.2.43: AnyView per halaman (pola v1.2.31) —
                    // detailView yang menempel langsung di TupleView
                    // TabView membuat tipe body terlalu dalam; 1.2.42
                    // menambah 2 lapis modifier di cabang ini, jadi
                    // dibungkus sekalian sebelum menimpa batas stack
                    // seperti cabang Bening.
                    AnyView(detailView(for: .downloads))
                        .tabItem { Label("Downloads", systemImage: "arrow.down.circle") }
                        .tag(AppTab.downloads)
                        .toolbar(hideTabBar ? .hidden : .visible, for: .tabBar)
                    AnyView(detailView(for: .browser))
                        .tabItem { Label("Browser", systemImage: "globe") }
                        .tag(AppTab.browser)
                        .toolbar(hideTabBar ? .hidden : .visible, for: .tabBar)
                    AnyView(detailView(for: .ai))
                        .tabItem { Label("AI", systemImage: "sparkles") }
                        .tag(AppTab.ai)
                        .toolbar(hideTabBar ? .hidden : .visible, for: .tabBar)
                    AnyView(detailView(for: .files))
                        .tabItem { Label("My Files", systemImage: "folder") }
                        .tag(AppTab.files)
                        .toolbar(hideTabBar ? .hidden : .visible, for: .tabBar)
                    AnyView(detailView(for: .tools))
                        .tabItem { Label("Tools", systemImage: "wrench.and.screwdriver") }
                        .tag(AppTab.tools)
                        .toolbar(hideTabBar ? .hidden : .visible, for: .tabBar)
                }
                // v1.2.42 + v1.2.45: opsi sembunyikan tab bar saat
                // scroll (hanya tab Browser) — pola yang sama dengan
                // pil chrome yang menciut. v1.2.45: modifier toolbar
                // HARUS menempel di tiap halaman tab, bukan di TabView
                // itu sendiri — yang menempel di TabView diabaikan
                // sistem, makanya di Reguler tab bar tidak pernah
                // sembunyi. Animasinya tetap lewat .animation di
                // bawah (value: hideTabBar, subtree TabView).
                .animation(.spring(response: 0.5, dampingFraction: 0.9), value: hideTabBar)
                .safeAreaInset(edge: .bottom) { MiniPlayerView() }
            }
        }
        .onChange(of: store.aiHandoff) { handoff in
            if handoff != nil { selectedTab = .ai }
        }
        // Menu bar macOS (v1.1.9): perintah dari MJRCommands datang
        // lewat NotificationCenter. Di iOS notifikasi ini tidak
        // pernah dikirim, jadi observer ini tidak berbuat apa-apa.
        .onReceive(NotificationCenter.default.publisher(for: .mjrNewDownload)) { _ in
            showingAdd = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .mjrOpenSettings)) { _ in
            showingSettings = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .mjrSelectTab)) { note in
            if let name = note.userInfo?["tab"] as? String {
                switch name {
                case "downloads": selectedTab = .downloads
                case "browser": selectedTab = .browser
                case "ai": selectedTab = .ai
                case "files": selectedTab = .files
                case "tools": selectedTab = .tools
                default: break
                }
            }
        }
        .overlay(alignment: .top) { clipboardBanner }
        .alert("Userscript diimpor", isPresented: Binding(get: { store.lastImportMessage != nil }, set: { if !$0 { store.lastImportMessage = nil } })) {
            Button("OK", role: .cancel) { store.lastImportMessage = nil }
        } message: {
            Text(store.lastImportMessage ?? "")
        }
        .onAppear { KeyboardDismissTap.installOnce() }
        .environmentObject(player)
        // Gaya kaca (Pengaturan → Tampilan) ditanam ke seluruh pohon:
        // helper mjrGlassCapsule/Disc membacanya lewat environment.
        .environment(\.mjrGlassStyle, store.browserSettings.glassStyle)
        // Lapisan buram Bening (v1.2.42, slider yang sama): helper
        // kaca membacanya lewat environment.
        .environment(\.mjrGlassFrost, store.browserSettings.glassFrost)
        .fullScreenCover(item: $player.videoTrack) { track in NativeVideoPlayerView(url: track.url) }
        .sheet(isPresented: $player.showFullPlayer) { FullPlayerView() }
    }

    /// Bar tab kaca bening gaya Swifgram (v1.2.33): kapsul empat tab
    /// (mjrGlassCapsule — .clear di iOS 26+ karena cabang ini hanya
    /// dipakai saat gaya Bening dipilih), literal labelnya sama persis
    /// dengan tabItem sistem supaya terjemahannya ikut. Gelembung
    /// seleksi di tiap tombol menggeser lewat matchedGeometryEffect
    /// dengan namespace yang sama, dianimasikan spring di HStack ini.
    private var customTabBar: some View {
        HStack(spacing: 0) {
            tabBarButton(tab: .downloads, title: "Downloads", systemImage: "arrow.down.circle")
            tabBarButton(tab: .browser, title: "Browser", systemImage: "globe")
            tabBarButton(tab: .ai, title: "AI", systemImage: "sparkles")
            tabBarButton(tab: .files, title: "My Files", systemImage: "folder")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 8)
        .mjrGlassCapsule()
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: TabBarWidthKey.self, value: proxy.size.width)
            }
        )
        .onPreferenceChange(TabBarWidthKey.self) { tabBarWidth = $0 }
        .overlay(alignment: .leading) {
            if scrubbing {
                scrubLens
            }
        }
        // v1.2.41: simultaneousGesture, bukan .gesture() biasa —
        // Button di dalam kapsul bisa mengalahkan gesture induk
        // biasa sehingga tekan lama tidak selalu diterima; gesture
        // simultan memastikan scrub tetap jalan sementara ketukan
        // biasa tetap lewat Button masing-masing (long-press yang
        // gagal tidak menelan tap).
        .simultaneousGesture(scrubGesture)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: selectedTab)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: scrubTab)
    }

    /// Lensa kaca scrub (v1.2.34): lingkaran kaca yang mengikuti
    /// jari saat tekan lama + geser, seperti lensa TabView sistem
    /// di video referensi — isi di bawahnya dibiaskan kaca
    /// (glassEffect .regular; di iOS lama material tipis). Ini
    /// pendekatan visual, bukan mesin scrub sistem: lensanya
    /// mengikuti jari terus-menerus, gelembungnya berpindah
    /// antar segmen, tab dipilih saat jari diangkat.
    private var scrubLens: some View {
        Group {
            if #available(iOS 26.0, *) {
                Circle()
                    .fill(.clear)
                    .glassEffect(.regular, in: Circle())
            } else {
                Circle().fill(.ultraThinMaterial)
            }
        }
        .frame(width: 84, height: 84)
        .overlay(Circle().stroke(.white.opacity(0.45), lineWidth: 1))
        .offset(x: scrubX - 42)
    }

    /// Tekan lama (0,3 dtk) lalu geser: lensa mengikuti jari,
    /// gelembung berpindah segmen dengan haptic tiap pindah, tab
    /// baru dipilih saat jari diangkat. Ketukan biasa tetap jalan
    /// lewat Button masing-masing (long-press yang gagal tidak
    /// menelan tap).
    private var scrubGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.3)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .local))
            .onChanged { value in
                switch value {
                case .first(true):
                    scrubbing = true
                    scrubTracker.lastTab = nil
                case .second(true, let drag):
                    if let drag {
                        scrubX = min(max(drag.location.x, 0), tabBarWidth)
                        let next = tab(at: drag.location.x)
                        if next != nil, next != scrubTracker.lastTab {
                            MJRHaptics.select()
                        }
                        scrubTab = next
                        scrubTracker.lastTab = next
                    }
                default:
                    break
                }
            }
            .onEnded { value in
                // v1.2.41: commit dari tracker (nilai segar), BUKAN
                // dari scrubTab @State — onEnded membaca @State
                // lewat closure yang menangkap nilai awal gesture,
                // itulah yang membuat 1.2.39/1.2.40 gagal: highlight
                // pindah, tab tidak pindah. Nilai drag tetap dipakai
                // sebagai fallback kalau payload-nya valid.
                var commit = scrubTracker.lastTab
                if case .second(true, let drag) = value, let drag, let tab = tab(at: drag.location.x) {
                    commit = tab
                }
                if let commit {
                    selectedTab = commit
                }
                scrubbing = false
                scrubTab = nil
                scrubTracker.lastTab = nil
            }
    }

    /// Segmen tab di posisi x (koordinat lokal kapsul): empat tombol
    /// sama lebar di dalam padding horizontal 6pt kapsul.
    private func tab(at x: CGFloat) -> AppTab? {
        guard tabBarWidth > 0 else { return nil }
        let segment = (tabBarWidth - 12) / 4
        guard segment > 0 else { return nil }
        let index = min(3, max(0, Int(floor((x - 6) / segment))))
        return [.downloads, .browser, .ai, .files][index]
    }

    private func tabBarButton(tab: AppTab, title: LocalizedStringKey, systemImage: String) -> some View {
        Button {
            selectedTab = tab
        } label: {
            VStack(spacing: 3) {
                // v1.2.40: samakan tebalnya dengan TabView sistem
                // (Reguler) — ikon 24pt semibold di semua keadaan,
                // label 10pt medium/semibold; sebelumnya 20pt tanpa
                // bobot + label regular, makanya kelihatan tipis.
                Image(systemName: systemImage)
                    .font(.system(size: 24, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: bubbleTab == tab ? .semibold : .medium))
            }
            .foregroundStyle(bubbleTab == tab ? Color.mjrAccent : Color.mjrMuted)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .padding(2)
        .background {
            if bubbleTab == tab {
                Capsule()
                    .fill(Color.mjrAccent.opacity(0.16))
                    .matchedGeometryEffect(id: "mjrTabSelectionBubble", in: tabSelectionNamespace)
            }
        }
    }

    /// Tombol Tools terpisah sendiri di kanan kapsul (v1.2.33,
    /// seperti tombol search di Swifgram): cakram kaca 52pt, ikon
    /// kunci-inggris; saat Tools aktif ikonnya aksen + cincin aksen
    /// tipis, karena tidak ada gelembung kapsul di luar bar.
    private var toolsDiscButton: some View {
        Button {
            selectedTab = .tools
        } label: {
            // v1.2.40: ikon cakram disamakan tebalnya dengan tab
            // sistem (24pt semibold), tetap tanpa label.
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(selectedTab == .tools ? Color.mjrAccent : Color.mjrMuted)
                .frame(width: 52, height: 52)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Tools"))
        .overlay {
            if selectedTab == .tools {
                Circle().stroke(Color.mjrAccent.opacity(0.5), lineWidth: 1.5)
            }
        }
        .mjrGlassDisc()
    }

    /// One source for the five root views, shared by the iPhone tab bar
    /// and the iPad sidebar detail column.
    @ViewBuilder
    private func detailView(for tab: AppTab) -> some View {
        switch tab {
        case .downloads:
            if isPadOrMac {
                // iPad/Mac (v1.1.9): list + detail berdampingan, bukan
                // push. Ketuk di list membuka detail di kolom kanan.
                NavigationSplitView {
                    downloadList
                        .navigationTitle(titleForCategory)
                        .toolbar { toolbarContent }
                } detail: {
                    if let id = selectedDownloadID, let item = store.item(id) {
                        DownloadDetailView(item: item)
                    } else {
                        ZStack {
                            Color.mjrBackground.ignoresSafeArea()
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
                            .mjrGlassCard(cornerRadius: 20)
                            .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.mjrBorder, lineWidth: 1))
                        }
                    }
                }
                .sheet(isPresented: $showingAdd) { AddURLView(presetURL: addURLPreset).mjrSheetGlass().scrollContentBackground(.hidden) }
                .sheet(isPresented: $showingGrabber) { VideoGrabberView().mjrSheetGlass().scrollContentBackground(.hidden) }
                .sheet(isPresented: $showingTorrent) { TorrentAddView().mjrSheetGlass().scrollContentBackground(.hidden) }
                .sheet(isPresented: $showingSettings) { SettingsView(showsDoneButton: true).mjrSheetGlass().scrollContentBackground(.hidden) }
                .alert("Hapus download?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
                    Button("Hapus + file", role: .destructive) { if let it = confirmDelete { store.remove(id: it.id, deleteFile: true) } }
                    Button("Hapus dari daftar", role: .destructive) { if let it = confirmDelete { store.remove(id: it.id) } }
                    Button("Batal", role: .cancel) {}
                }
                .alert("Hapus \(confirmDeleteMany?.count ?? 0) download?", isPresented: Binding(get: { confirmDeleteMany != nil }, set: { if !$0 { confirmDeleteMany = nil } })) {
                    Button("Hapus + file", role: .destructive) {
                        if let ids = confirmDeleteMany { ids.forEach { store.remove(id: $0, deleteFile: true) } }
                        confirmDeleteMany = nil
                        downloadSelection.removeAll()
                    }
                    Button("Hapus dari daftar", role: .destructive) {
                        if let ids = confirmDeleteMany { ids.forEach { store.remove(id: $0) } }
                        confirmDeleteMany = nil
                        downloadSelection.removeAll()
                    }
                    Button("Batal", role: .cancel) {}
                }
            } else {
                NavigationStack(path: $downloadPath) {
                    downloadList
                        .navigationTitle(titleForCategory)
                        .toolbar { toolbarContent }
                        .navigationDestination(for: UUID.self) { id in
                            if let item = store.item(id) { DownloadDetailView(item: item) }
                        }
                        .sheet(isPresented: $showingAdd) { AddURLView(presetURL: addURLPreset).mjrSheetGlass().scrollContentBackground(.hidden) }
                        .sheet(isPresented: $showingGrabber) { VideoGrabberView().mjrSheetGlass().scrollContentBackground(.hidden) }
                        .sheet(isPresented: $showingTorrent) { TorrentAddView().mjrSheetGlass().scrollContentBackground(.hidden) }
                        .sheet(isPresented: $showingSettings) { SettingsView(showsDoneButton: true).mjrSheetGlass().scrollContentBackground(.hidden) }
                        .alert("Hapus download?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
                            Button("Hapus + file", role: .destructive) { if let it = confirmDelete { store.remove(id: it.id, deleteFile: true) } }
                            Button("Hapus dari daftar", role: .destructive) { if let it = confirmDelete { store.remove(id: it.id) } }
                            Button("Batal", role: .cancel) {}
                        }
                        .alert("Hapus \(confirmDeleteMany?.count ?? 0) download?", isPresented: Binding(get: { confirmDeleteMany != nil }, set: { if !$0 { confirmDeleteMany = nil } })) {
                            Button("Hapus + file", role: .destructive) {
                                if let ids = confirmDeleteMany { ids.forEach { store.remove(id: $0, deleteFile: true) } }
                                confirmDeleteMany = nil
                                downloadSelection.removeAll()
                            }
                            Button("Hapus dari daftar", role: .destructive) {
                                if let ids = confirmDeleteMany { ids.forEach { store.remove(id: $0) } }
                                confirmDeleteMany = nil
                                downloadSelection.removeAll()
                            }
                            Button("Batal", role: .cancel) {}
                        }
                }
            }
        case .browser:
            BrowserView(onExitToDownloads: { selectedTab = .downloads })
        case .ai:
            AIChatView()
        case .files:
            DownloadedFilesView()
        case .tools:
            NavigationStack { ToolsHubView() }
        }
    }

    /// True di iPad + Mac (v1.1.9): layout dua kolom / shell desktop.
    /// (Di Catalyst, userInterfaceIdiom juga .pad — tapi cabang Mac
    /// di body dicek duluan lewat MacSupport.isMac.)
    private var isPadOrMac: Bool {
        MacSupport.isMac || UIDevice.current.userInterfaceIdiom == .pad
    }

    private var titleForCategory: String {
        store.selectedCategory == .all ? "MJR Browser" : store.selectedCategory.rawValue
    }

    private var activeDownloadCount: Int { store.items.filter { $0.state == .downloading }.count }
    private var aggregateSpeed: Double { store.items.filter { $0.state == .downloading }.reduce(0) { $0 + $1.speedBytesPerSec } }
    private var totalDownloadedBytes: Int64 { store.items.reduce(0) { $0 + $1.downloadedBytes } }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button { addURLPreset = ""; showingAdd = true } label: { Label("Add URL…", systemImage: "link") }
                Button { showingTorrent = true } label: {
                    Label { Text("Add Torrent…") } icon: { MagnetMark(color: Color.mjrWarning) }
                }
                Button { showingGrabber = true } label: { Label("Grab Video from Page…", systemImage: "play.rectangle") }
                if let clip = store.lastClipboardURL {
                    Button { addURLPreset = clip; store.pendingClipboardURL = nil; showingAdd = true } label: { Label("Add from Clipboard", systemImage: "doc.on.clipboard") }
                }
            } label: { Image(systemName: "plus") }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button { store.startAll() } label: { Image(systemName: "play.fill") }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button { store.pauseAll() } label: { Image(systemName: "pause.fill") }
        }
        ToolbarItem(placement: .topBarLeading) {
            Menu {
                Picker("Kategori", selection: Binding(get: { store.selectedCategory }, set: { store.selectedCategory = $0 })) {
                    ForEach(DownloadCategory.allCases) { cat in
                        Label("\(cat.rawValue) (\(store.count(for: cat)))", systemImage: cat.systemImage).tag(cat)
                    }
                }
            } label: {
                Label(store.selectedCategory.rawValue, systemImage: "line.3.horizontal.decrease.circle")
            }
        }
        ToolbarItem(placement: .topBarLeading) {
            Button { showingSettings = true } label: { Image(systemName: "gearshape") }
        }
        ToolbarItem(placement: .topBarLeading) {
            Button {
                if downloadEditing { downloadSelection.removeAll() }
                downloadEditing.toggle()
            } label: {
                Text(downloadEditing ? "Selesai" : "Edit")
                    .fontWeight(downloadEditing ? .semibold : .regular)
            }
        }
    }

    private var downloadList: some View {
        // Plain List: selection is driven by the row Buttons below, not
        // by List(selection:), which swallowed taps in normal mode and
        // selected rows instead of navigating to the detail view.
        List {
            Section {
                HStack(spacing: 12) {
                    MJRStatCard(icon: "arrow.down.circle", label: "Aktif", value: "\(activeDownloadCount)", accent: .mjrAccent)
                    MJRStatCard(icon: "speedometer", label: "Kecepatan", value: formatSpeed(aggregateSpeed), accent: .mjrAccent2)
                    MJRStatCard(icon: "archivebox", label: "Total", value: formatBytes(totalDownloadedBytes), accent: .mjrSuccess)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 4, trailing: 16))
                .listRowSeparator(.hidden)
            }
            if store.filteredItems().isEmpty {
                MJREmptyState(icon: "arrow.down.circle", title: "No downloads", message: "Tap + to add a link, a torrent, or grab a video from a page.")
            }
            ForEach(store.filteredItems()) { item in
                // Tap + long-press as gestures, not a Button: a Button's
                // tap lost to the long-press recognizer on slower
                // presses, and the long-press handler is a no-op while
                // editing — so some taps in edit mode visibly did
                // nothing (the .200 intermittent-selection bug). The
                // tap/long-press pair coexists reliably; the row keeps
                // its button trait for accessibility.
                HStack(spacing: 12) {
                    if isDownloadEditing {
                        DownloadSelectionMark(selected: downloadSelection.contains(item.id))
                    }
                    DownloadRowView(item: item)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !isDownloadEditing && !isPadOrMac {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
                .modifier(MacDownloadRowCard())
                .accessibilityAddTraits(.isButton)
                .onTapGesture {
                    if isDownloadEditing {
                        MJRHaptics.select()
                        if downloadSelection.contains(item.id) {
                            downloadSelection.remove(item.id)
                        } else {
                            downloadSelection.insert(item.id)
                        }
                    } else if isPadOrMac {
                        // iPad/Mac: ketuk memilih detail di kolom kanan,
                        // bukan push (tidak ada NavigationStack di sini).
                        selectedDownloadID = item.id
                    } else {
                        downloadPath.append(item.id)
                    }
                }
                .onLongPressGesture {
                    // Long press enters selection mode with this row marked,
                    // the same gesture as Mail/Photos.
                    if !isDownloadEditing {
                        downloadEditing = true
                        downloadSelection.insert(item.id)
                    }
                }
                .contextMenu {
                    if item.state == .downloading { Button("Pause") { store.pause(id: item.id) } }
                    if item.state == .paused || item.state == .failed || item.state == .queued { Button("Resume / Start") { store.start(id: item.id) } }
                    Button("Retry from scratch") { store.retry(id: item.id) }
                    Button("Delete", role: .destructive) { confirmDelete = item }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) { confirmDelete = item } label: { Label("Delete", systemImage: "trash") }
                }
                .swipeActions(edge: .leading) {
                    if item.state == .downloading {
                        Button { store.pause(id: item.id) } label: { Label("Pause", systemImage: "pause.fill") }.tint(.orange)
                    } else {
                        Button { store.start(id: item.id) } label: { Label("Start", systemImage: "play.fill") }.tint(.green)
                    }
                }
            }
        }
        // v1.2.34, khusus Bening: kolom Search dipaksa ke laci
        // navigation bar dan selalu tampil. Penempatan otomatis
        // iOS 26 menaruh kolom Search di bawah (tepat di zona
        // kapsul tab bar kustom), sehingga placeholder-nya
        // kelihatan menembus kaca bening dan tertutup kapsul.
        // Mode Reguler memakai penempatan otomatis sistem seperti
        // semula, karena TabView sistem yang mengaturnya.
        .searchable(text: $store.searchText, placement: store.browserSettings.glassStyle == .clear ? .navigationBarDrawer(displayMode: .always) : .automatic, prompt: "Search downloads")
        .refreshable { store.checkClipboard() }
        .scrollContentBackground(.hidden)
        .background(Color.mjrBackground)
        .onChange(of: isDownloadEditing) { editing in
            // A stale selection must never linger: leaving Edit mode clears it.
            if !editing { downloadSelection.removeAll() }
        }
        .safeAreaInset(edge: .bottom) {
            if !downloadSelection.isEmpty {
                // Opsi D (dock tersegmen) gaya Liquid Glass iOS 26:
                // satu pil kaca (glassEffect asli di iOS 26+, material
                // di iOS lama) berisi empat segmen yang dipisah garis
                // rambut samar — jumlah, Semua, Hapus (cakram kaca
                // merah), Batal. Perilaku sama persis dengan bilah
                // sebelumnya: Hapus membuka konfirmasi yang sama,
                // Batal mengosongkan pilihan, Semua menandai semua
                // hasil filter.
                HStack {
                    Spacer()
                    HStack(spacing: 0) {
                        VStack(spacing: 1) {
                            Text("\(downloadSelection.count)")
                                .font(.headline)
                            Text("dipilih")
                                .font(.caption2).fontWeight(.semibold)
                                .foregroundStyle(Color.mjrMuted)
                        }
                        .padding(.horizontal, 15)
                        Rectangle()
                            .fill(Color.primary.opacity(0.12))
                            .frame(width: 1, height: 56)
                        Button {
                            downloadSelection = Set(store.filteredItems().map(\.id))
                        } label: {
                            VStack(spacing: 1) {
                                Image(systemName: "checkmark.circle")
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundStyle(Color.mjrAccent)
                                Text("Semua")
                                    .font(.caption2).fontWeight(.semibold)
                                    .foregroundStyle(Color.mjrMuted)
                            }
                            .frame(maxHeight: .infinity)
                            .padding(.horizontal, 15)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Rectangle()
                            .fill(Color.primary.opacity(0.12))
                            .frame(width: 1, height: 56)
                        Button(role: .destructive) { confirmDeleteMany = downloadSelection } label: {
                            VStack(spacing: 2) {
                                ZStack {
                                    Image(systemName: "trash")
                                        .font(.system(size: 17, weight: .semibold))
                                        .foregroundStyle(.white)
                                }
                                .frame(width: 40, height: 40)
                                .mjrGlassDestructiveDisc()
                                Text("Hapus")
                                    .font(.caption2).fontWeight(.semibold)
                                    .foregroundStyle(Color.mjrError)
                            }
                            .frame(maxHeight: .infinity)
                            .padding(.horizontal, 15)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Rectangle()
                            .fill(Color.primary.opacity(0.12))
                            .frame(width: 1, height: 56)
                        Button {
                            downloadSelection.removeAll()
                        } label: {
                            VStack(spacing: 1) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 20, weight: .semibold))
                                Text("Batal")
                                    .font(.caption2).fontWeight(.semibold)
                                    .foregroundStyle(Color.mjrMuted)
                            }
                            .frame(maxHeight: .infinity)
                            .padding(.horizontal, 15)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    // Tinggi dock dikunci: garis pemisah Rectangle
                    // tanpa tinggi pasti akan mengembang mengisi
                    // seluruh layar di dalam safeAreaInset (.204).
                    .frame(height: 56)
                    .mjrGlassCapsule()
                    Spacer()
                }
                .padding(.horizontal, 12)
                // v1.2.42: dock diangkat setinggi clearance chrome
                // Bening terukur — di Reguler clearance-nya nol, jadi
                // padding tetap 8 seperti semula.
                .padding(.bottom, 8 + bottomChromeClearance)
            }
        }
    }

    @ViewBuilder
    private var clipboardBanner: some View {
        if let url = store.pendingClipboardURL {
            HStack {
                Image(systemName: "doc.on.clipboard")
                Text(url).lineLimit(1).font(.caption)
                Button("Add") { addURLPreset = url; store.pendingClipboardURL = nil; showingAdd = true }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                Button { store.pendingClipboardURL = nil } label: { Image(systemName: "xmark") }
            }
            .padding(8)
            .mjrGlassCard(cornerRadius: 12)
            .padding()
            .shadow(radius: 4)
        }
    }
}

// MARK: - Selection mark (Downloads edit mode)

/// The round mark at the leading edge of a download row while
/// editing: a hollow ring when unmarked, a filled accent disc with
/// a white check when marked, with a small pop on toggle.
struct DownloadSelectionMark: View {
    var selected: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(selected ? Color.mjrAccent : Color.clear)
            Circle()
                .strokeBorder(selected ? Color.mjrAccent : Color.mjrBorder, lineWidth: 2)
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 24, height: 24)
        .overlay {
            // Cincin halo tipis di sekeliling tanda yang aktif (Opsi C/E).
            Circle()
                .strokeBorder(Color.mjrAccent.opacity(selected ? 0.20 : 0), lineWidth: 3)
                .frame(width: 30, height: 30)
        }
        .scaleEffect(selected ? 1.0 : 0.9)
        .animation(.snappy(duration: 0.25), value: selected)
    }
}

struct DownloadRowView: View {
    var item: DownloadItem
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(item.category.mjrTint.opacity(0.16))
                    .frame(width: 44, height: 44)
                Image(systemName: item.category.systemImage)
                    .foregroundStyle(item.category.mjrTint)
                    .font(.system(size: 18, weight: .semibold))
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(item.fileName).lineLimit(1).font(.headline)
                    Spacer()
                    MJRStatusBadge(text: item.state.label, tone: statusTone)
                }
                MJRProgressBar(progress: item.progress, segments: item.segments, totalBytes: item.totalBytes, failed: item.state == .failed)
                HStack {
                    Text(item.totalBytes.map { formatBytes($0) } ?? "Unknown size").font(.caption).foregroundStyle(.secondary)
                    if item.state == .downloading {
                        Text(formatSpeed(item.speedBytesPerSec)).font(.caption).foregroundStyle(.secondary)
                        Text("ETA \(formatETA(item.etaSeconds))").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(Int(item.progress * 100))%").font(.caption.monospacedDigit())
                }
                if let err = item.errorMessage, item.state == .failed {
                    Text(err).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
                if item.checksumVerified == false {
                    Text("Checksum mismatch — file may be corrupt.").font(.caption).foregroundStyle(.red)
                }
            }
        }
        .padding(.vertical, 4)
    }
    private var statusTone: MJRStatusTone {
        switch item.state {
        case .completed: return .success
        case .failed: return .error
        case .downloading: return .accent
        case .paused: return .warning
        case .queued: return .muted
        case .verifying: return .teal
        }
    }
}

struct SegmentBarView: View {
    var segments: [SegmentState]
    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 1) {
                ForEach(segments.indices, id: \.self) { i in
                    let seg = segments[i]
                    let total = max(1, seg.end - seg.start + 1)
                    let frac = CGFloat(seg.downloaded) / CGFloat(total)
                    Rectangle()
                        .fill(frac >= 1 ? Color.green : Color.accentColor)
                        .frame(width: max(2, (geo.size.width / CGFloat(segments.count)) * 0.9))
                        .opacity(0.35 + 0.65 * frac)
                }
            }
        }
        .frame(height: 6)
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }
}

struct AddURLView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    var presetURL: String = ""
    @State private var url = ""
    @State private var fileName = ""
    @State private var category: DownloadCategory = .other
    @State private var connections = 8
    @State private var referer = ""
    @State private var checksumType = "None"
    @State private var checksumValue = ""
    @State private var debridService: DebridService?
    @State private var busy = false
    @State private var message = ""
    @State private var probed: ProbeResult?

    var body: some View {
        NavigationStack {
            Form {
                Section("Link") {
                    TextField("https://example.com/file.zip", text: $url)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onChange(of: url) { _ in probed = nil }
                    Button("Probe link (size / resume)") { Task { await probe() } }
                        .disabled(busy || url.isEmpty)
                    if let p = probed {
                        LabeledContent("Size", value: p.totalBytes.map { formatBytes($0) } ?? "Unknown")
                        LabeledContent("Resume", value: p.acceptRanges ? "Supported" : "Not supported")
                        if let mime = p.mimeType { LabeledContent("Type", value: mime) }
                    }
                    TextField("Save as (optional)", text: $fileName)
                    Picker("Category", selection: $category) {
                        ForEach(DownloadCategory.allCases.filter { $0 != .all }) { Text($0.rawValue).tag($0) }
                    }
                    HStack {
                        Text("Connections")
                        Slider(value: Binding(get: { Double(connections) }, set: { connections = Int($0) }), in: 1...60, step: 1)
                        Text("\(connections)").frame(width: 28, alignment: .trailing)
                    }
                    TextField("Referer (optional)", text: $referer)
                }
                Section("Checksum (optional)") {
                    Picker("Type", selection: $checksumType) {
                        Text("None").tag("None"); Text("MD5").tag("MD5"); Text("SHA1").tag("SHA1"); Text("SHA256").tag("SHA256")
                    }
                    TextField("Expected hash", text: $checksumValue).textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Section("Debrid (optional)") {
                    Picker("Service", selection: $debridService) {
                        Text("None").tag(nil as DebridService?)
                        ForEach(DebridService.allCases) { Text($0.rawValue).tag($0 as DebridService?) }
                    }
                    Text("Unrestricts a file-host link with your own key from Settings → Debrid.").font(.caption).foregroundStyle(.secondary)
                }
                if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary) }
                if url.lowercased().contains(".m3u8") {
                    Section("HLS") {
                        Text("This is an .m3u8 playlist. Use “Download HLS” to fetch its segments into one file (unencrypted playlists only).")
                        Button("Download HLS") { Task { await downloadHLS() } }.disabled(busy)
                    }
                }
            }
            .navigationTitle("Add Download")
            .scrollContentBackground(.hidden)
            .background(Color.mjrBackground)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { Task { await add() } }.disabled(busy || url.isEmpty)
                }
            }
            .onAppear {
                url = presetURL
                connections = store.settings.maxConnections
                if let clip = UIPasteboard.general.string, url.isEmpty, clip.hasPrefix("http") { url = clip }
            }
        }
    }

    private func probe() async {
        busy = true; defer { busy = false }
        guard let u = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) else { message = "URL tidak valid."; return }
        do {
            let p = try await DownloadEngine.probe(url: u, settings: store.settings, referer: referer.isEmpty ? nil : referer)
            probed = p
            if fileName.isEmpty, let fn = p.fileName { fileName = fn }
            if let mime = p.mimeType { category = DownloadCategory.from(fileName: fileName.isEmpty ? u.lastPathComponent : fileName, mime: mime) }
            message = ""
        } catch { message = "Probe gagal: \(error.localizedDescription)" }
    }

    private func add() async {
        busy = true; defer { busy = false }
        var finalURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let service = debridService {
            do { finalURL = try await DebridClient.unrestrict(finalURL, service: service) }
            catch { message = "Debrid gagal: \(error.localizedDescription)"; busy = false; return }
        }
        let name = fileName.isEmpty ? nil : fileName
        if store.addItem(urlString: finalURL, fileName: name, category: category, connections: connections, checksumType: checksumType == "None" ? nil : checksumType, checksumValue: checksumValue.isEmpty ? nil : checksumValue, referer: referer.isEmpty ? nil : referer) != nil {
            dismiss()
        } else { message = store.lastError ?? "Gagal menambah download." }
    }

    private func downloadHLS() async {
        busy = true; defer { busy = false }
        guard let u = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        let name = fileName.isEmpty ? "stream.ts" : fileName
        let dest = store.downloadsDir.appendingPathComponent(name)
        do {
            try await VideoGrabber.downloadHLS(playlistURL: u, destination: dest, settings: store.settings, onProgress: nil)
            var item = DownloadItem(url: url, fileName: name, category: .video, state: .completed, totalBytes: (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64), downloadedBytes: (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? 0)
            item.completedAt = Date()
            store.items.insert(item, at: 0); store.save()
            dismiss()
        } catch { message = "HLS gagal: \(error.localizedDescription)" }
    }
}

struct DownloadDetailView: View {
    @EnvironmentObject var store: DownloadStore
    @EnvironmentObject var player: MediaPlayer
    var item: DownloadItem
    @State private var extracted: [URL] = []
    @State private var extractMessage = ""
    @State private var showingRelink = false
    @State private var relinkURL = ""
    @State private var relinkMessage = ""
    @State private var relinkBusy = false
    @State private var mergeMessage = ""
    @State private var mergeBusy = false

    var body: some View {
        Form {
            Section {
                HStack {
                    MJRStatusBadge(text: item.state.label, tone: detailStatusTone)
                    Spacer()
                    Text("\(Int(item.progress * 100))%").font(.caption.monospacedDigit())
                }
                MJRProgressBar(progress: item.progress, segments: item.segments, totalBytes: item.totalBytes, failed: item.state == .failed)
            }
            Section("File") {
                LabeledContent("Name", value: item.fileName)
                LabeledContent("URL", value: item.url)
                LabeledContent("Category", value: item.category.rawValue)
                LabeledContent("Size", value: item.totalBytes.map { formatBytes($0) } ?? "Unknown")
                LabeledContent("Downloaded", value: formatBytes(item.downloadedBytes))
                LabeledContent("Speed", value: formatSpeed(item.speedBytesPerSec))
                LabeledContent("ETA", value: formatETA(item.etaSeconds))
                LabeledContent("Connections", value: "\(item.connections)")
                LabeledContent("Resume", value: item.resumeSupported ? "Supported" : "Unknown / not supported")
                if let mime = item.mimeType { LabeledContent("MIME", value: mime) }
                if let site = item.site { LabeledContent("Server", value: site) }
                if let type = item.checksumType, let value = item.checksumValue {
                    LabeledContent("Checksum", value: "\(type): \(value)")
                    LabeledContent("Verified", value: item.checksumVerified.map { $0 ? "Yes" : "NO — mismatch" } ?? "Not checked")
                }
                if let err = item.errorMessage { Text(err).foregroundStyle(.red).font(.caption) }
            }
            if !item.segments.isEmpty {
                Section("Connections") {
                    SegmentBarView(segments: item.segments).frame(height: 10)
                    ForEach(item.segments.indices, id: \.self) { i in
                        let seg = item.segments[i]
                        LabeledContent("Connection \(i + 1)", value: "\(formatBytes(seg.downloaded)) / \(formatBytes(seg.end - seg.start + 1))")
                    }
                }
            }
            Section("Actions") {
                if item.state == .downloading { Button("Pause") { store.pause(id: item.id) } }
                if item.state != .downloading && item.state != .completed { Button("Start / Resume") { store.start(id: item.id) } }
                Button("Retry from scratch") { store.retry(id: item.id) }
                if item.state == .failed && !item.isTorrent {
                    Button("Tempel URL baru") {
                        relinkURL = item.sourceURL ?? ""
                        relinkMessage = ""
                        showingRelink = true
                    }
                }
                if item.state == .completed {
                    if let kind = playableKind {
                        Button("Putar") { player.playFile(url: store.downloadsDir.appendingPathComponent(item.fileName), kind: kind) }
                    }
                    ShareLink(item: store.downloadsDir.appendingPathComponent(item.fileName)) { Label("Share file", systemImage: "square.and.arrow.up") }
                    if ArchiveExtractor.isSupportedArchive(item.fileName) {
                        Button("Extract ZIP here") { extract() }
                    }
                    if (item.fileName as NSString).pathExtension.lowercased() == "rar" || (item.fileName as NSString).pathExtension.lowercased() == "7z" {
                        Text("7z / RAR extraction needs the 7-Zip helper on desktop and is not available on iOS.").font(.caption).foregroundStyle(.secondary)
                    }
                    if let audioURL = mergeAudioURL {
                        Button("Gabung dengan audio") { mergeWithAudio(audioURL) }
                            .disabled(mergeBusy)
                        if mergeBusy { ProgressView() }
                        if !mergeMessage.isEmpty { Text(mergeMessage).font(.caption) }
                    }
                }
                if !extractMessage.isEmpty { Text(extractMessage).font(.caption) }
                ForEach(extracted, id: \.self) { url in Text(url.lastPathComponent).font(.caption) }
                Button("Delete download", role: .destructive) { store.remove(id: item.id) }
            }
            if item.isTorrent {
                Section("Torrent") {
                    Text("Torrent downloads in this port are experimental: open Add Torrent and pick a .torrent file for peer download. Magnet placeholders do not download by themselves.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(item.fileName)
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Color.mjrBackground)
        .sheet(isPresented: $showingRelink) {
            NavigationStack {
                Form {
                    Section {
                        Text("Tempel tautan ASAL unduhan ini — tautan halaman atau tautan yang pertama kali ditempel — bukan alamat hasil redirect yang sudah kedaluwarsa. Progres \(Int(item.progress * 100))% yang sudah terunduh dipertahankan kalau ukuran filenya sama.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("https://…", text: $relinkURL)
                            .disableAutocorrection(true)
                            .textInputAutocapitalization(.never)
                        Button("Tempel dari clipboard") {
                            if let pasted = UIPasteboard.general.string {
                                relinkURL = pasted
                            }
                        }
                        if relinkBusy { ProgressView() }
                        if !relinkMessage.isEmpty {
                            Text(relinkMessage).font(.caption).foregroundStyle(.red)
                        }
                        Button("Simpan & periksa tautan") {
                            relinkBusy = true
                            relinkMessage = ""
                            let id = item.id
                            let text = relinkURL
                            Task {
                                let err = await store.relinkItem(id: id, urlString: text)
                                relinkBusy = false
                                if let err {
                                    relinkMessage = err
                                } else {
                                    showingRelink = false
                                }
                            }
                        }
                        .disabled(relinkBusy || relinkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .navigationTitle("URL baru")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Batal") { showingRelink = false }
                    }
                }
            }
            .mjrSheetGlass()
            .scrollContentBackground(.hidden)
            .presentationDetents([.medium])
        }
    }

    private var detailStatusTone: MJRStatusTone {
        switch item.state {
        case .completed: return .success
        case .failed: return .error
        case .downloading: return .accent
        case .paused: return .warning
        case .queued: return .muted
        case .verifying: return .teal
        }
    }

    /// The matching completed audio file for this video, if one
    /// shares the video's base name (the fallback queue names the
    /// audio after the video title, e.g. "Judul Video.m4a"). Only
    /// MP4-family audio is offered: AVFoundation's MP4 passthrough
    /// cannot carry Opus/WebM audio either.
    /// Audio/video kind of this file, if the player can open it.
    private var playableKind: MediaTrack.Kind? {
        let ext = (item.fileName as NSString).pathExtension.lowercased()
        if MediaPlayer.audioExtensions.contains(ext) { return .audio }
        if MediaPlayer.videoExtensions.contains(ext) { return .video }
        return nil
    }

    private var mergeAudioURL: URL? {
        guard item.state == .completed else { return nil }
        let ext = (item.fileName as NSString).pathExtension.lowercased()
        guard ["mp4", "mov", "m4v"].contains(ext) else { return nil }
        let base = (item.fileName as NSString).deletingPathExtension
        let files = (try? FileManager.default.contentsOfDirectory(at: store.downloadsDir, includingPropertiesForKeys: nil)) ?? []
        for audioExt in ["m4a", "aac", "mp3"] {
            if let match = files.first(where: { $0.lastPathComponent == "\(base).\(audioExt)" }) {
                return match
            }
        }
        return nil
    }

    /// Merges this completed video with its matching audio into one
    /// .mp4 (AVFoundation passthrough, no re-encoding — original
    /// quality, seconds). The merged file is registered as a new
    /// download; the two sources are kept.
    private func mergeWithAudio(_ audioURL: URL) {
        mergeBusy = true
        mergeMessage = ""
        let videoURL = store.downloadsDir.appendingPathComponent(item.fileName)
        let base = (item.fileName as NSString).deletingPathExtension
        let name = store.uniqueDownloadFileName("\(base) (gabung).mp4")
        let dest = store.downloadsDir.appendingPathComponent(name)
        Task {
            do {
                try await MediaMuxer.mux(videoFile: videoURL, audioFile: audioURL, outputFile: dest)
                await MainActor.run { store.registerCompletedFile(at: dest, sourceURL: item.url, fileName: name) }
                await MainActor.run { mergeMessage = "Berhasil digabung: \(name)" }
            } catch {
                try? FileManager.default.removeItem(at: dest)
                await MainActor.run { mergeMessage = "Gagal gabung: \(error.localizedDescription)" }
            }
            await MainActor.run { mergeBusy = false }
        }
    }

    private func extract() {
        do {
            let dest = store.downloadsDir.appendingPathComponent((item.fileName as NSString).deletingPathExtension)
            extracted = try ArchiveExtractor.extract(zipURL: store.downloadsDir.appendingPathComponent(item.fileName), to: dest)
            extractMessage = "Extracted \(extracted.count) file(s) to \(dest.lastPathComponent)."
        } catch { extractMessage = "Extract gagal: \(error.localizedDescription)" }
    }
}

// MARK: - Mac download row card (v1.1.19)

/// On Mac the download rows are translucent glass cards (mock);
/// on iPhone the rows are untouched.
private struct MacDownloadRowCard: ViewModifier {
    func body(content: Content) -> some View {
        if MacSupport.isMac {
            content
                .mjrGlassCard(cornerRadius: 14)
                .listRowInsets(EdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
        } else {
            content
        }
    }
}
