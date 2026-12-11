import SwiftUI
import QuickLook
import UniformTypeIdentifiers

// MARK: - Settings

/// A fill-in numeric field for Settings rows: type the number directly
/// instead of tapping a stepper. Digits are committed as typed; the value
/// is clamped to the range when editing ends (live clamping would fight
/// typing, e.g. a port starting with "8" is below the 1024 minimum).
private struct IntField: View {
    var label: String
    @Binding var value: Int
    var range: ClosedRange<Int>
    var suffix: String = ""
    @State private var text: String
    @FocusState private var focused: Bool

    init(_ label: String, value: Binding<Int>, in range: ClosedRange<Int>, suffix: String = "") {
        self.label = label
        self._value = value
        self.range = range
        self.suffix = suffix
        self._text = State(initialValue: String(value.wrappedValue))
    }

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            TextField("", text: $text)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .focused($focused)
                .frame(width: 80)
                .onChange(of: text) { newValue in
                    let digits = newValue.filter(\.isNumber)
                    if digits != newValue { text = digits; return }
                    if let n = Int(digits) { value = n }
                }
                .onChange(of: focused) { isFocused in
                    if !isFocused { commit() }
                }
                .onChange(of: value) { newValue in
                    if !focused, text != String(newValue) { text = String(newValue) }
                }
                .onDisappear { commit() }
            if !suffix.isEmpty { Text(suffix).foregroundStyle(.secondary) }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Selesai") { focused = false }
            }
        }
    }

    private func commit() {
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        if clamped != value { value = clamped }
        if text != String(clamped) { text = String(clamped) }
    }
}

/// Speed-limit row: a dropdown of presets (including unlimited) plus a
/// custom value with a KB/MB/GB unit choice. Stored as KB/s; 0 means
/// unlimited.
private struct SpeedLimitRow: View {
    @Binding var kbps: Int
    @State private var customUnit: Int
    @State private var previousUnit: Int

    private static let presets: [Int] = [0, 100, 256, 512, 1024, 5120, 10240, 51200, 102400, 1048576]

    init(kbps: Binding<Int>) {
        self._kbps = kbps
        let unit = Self.unit(for: kbps.wrappedValue)
        self._customUnit = State(initialValue: unit)
        self._previousUnit = State(initialValue: unit)
    }

    private static func multiplier(_ unit: Int) -> Int { unit == 2 ? 1048576 : unit == 1 ? 1024 : 1 }

    /// Largest unit that divides the value exactly, so entering custom
    /// mode never changes the stored limit.
    private static func unit(for value: Int) -> Int {
        if value > 0, value % 1048576 == 0 { return 2 }
        if value >= 1024, value % 1024 == 0 { return 1 }
        return 0
    }

    private static func presetLabel(_ value: Int) -> String {
        if value == 0 { return "Tanpa batas" }
        if value == 1048576 { return "1 GB/s" }
        if value >= 1024 { return "\(value / 1024) MB/s" }
        return "\(value) KB/s"
    }

    private var presetSelection: Binding<Int> {
        Binding(
            get: { kbps == 0 || Self.presets.contains(kbps) ? kbps : -1 },
            set: { new in
                if new == -1 {
                    let unit = Self.unit(for: kbps)
                    customUnit = unit
                    previousUnit = unit
                } else {
                    kbps = new
                }
            }
        )
    }

    private var customValue: Binding<Int> {
        let mult = Self.multiplier(customUnit)
        return Binding(
            get: { kbps / mult },
            set: { kbps = min(max($0, 0), 1048576 / mult) * mult }
        )
    }

    var body: some View {
        Picker("Speed limit", selection: presetSelection) {
            ForEach(Self.presets, id: \.self) { Text(Self.presetLabel($0)).tag($0) }
            Text("Kustom…").tag(-1)
        }
        if presetSelection.wrappedValue == -1 {
            IntField("Kecepatan kustom", value: customValue, in: 0...(1048576 / Self.multiplier(customUnit)))
            Picker("Satuan", selection: $customUnit) {
                Text("KB/s").tag(0); Text("MB/s").tag(1); Text("GB/s").tag(2)
            }
            .pickerStyle(.segmented)
            .onChange(of: customUnit) { newUnit in
                let display = kbps / Self.multiplier(previousUnit)
                kbps = display * Self.multiplier(newUnit)
                previousUnit = newUnit
            }
        }
    }
}

/// Which slice of Settings to show. The Tools hub cards that land in
/// Settings open a focused slice — only that card's own section — instead
/// of the whole form; nil means the full form (gear, Downloads toolbar).
enum SettingsFocus: Hashable {
    case debrid, remote, network, download, appearance, browser, about

    var title: String {
        switch self {
        case .debrid: return "Debrid"
        case .remote: return "Remote Control"
        case .network: return "Proxy & DNS"
        case .download: return "Download"
        case .appearance: return "Tampilan & Bahasa"
        case .browser: return "Browser"
        case .about: return "Tentang"
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    /// In the bottom tab bar there is nothing to dismiss, so the Done
    /// button is hidden; as a sheet it stays.
    var showsDoneButton: Bool = true
    var focus: SettingsFocus? = nil
    @State private var settingsQuery = ""
    @State private var cacheBytes: Int64 = 0
    @State private var cacheMessage: String?
    @State private var editingDebrid: DebridService?
    @State private var debridDraft = ""
    @State private var debridTick = 0
    @State private var debridDeleteCandidate: DebridService?
    @State private var remoteToken = ""
    @State private var tokenCopied = false
    @State private var showingRegenerateConfirm = false
    @State private var showingFileSharing = false
    var body: some View {
        // In the tab bar the system (Lainnya overflow) navigation
        // already provides the bar — a second NavigationStack here
        // stacked a second bar under the back button and pushed the
        // title far down. As a sheet there is no outer bar, so the
        // stack (and the Done button) stays.
        Group {
            if showsDoneButton {
                NavigationStack { settingsContent }
            } else {
                settingsContent
            }
        }
    }

    /// Hub vs slice: focus == nil shows the redesigned hub; a focus
    /// shows only that slice's form.
    private var settingsContent: some View {
        Group {
            if focus == nil {
                settingsHub
            } else {
                settingsForm
            }
        }
    }

    private var settingsForm: some View {
        Form {
            if focus == .download {
                Section("Download") {
                    HStack {
                        Text("Max connections per download")
                        Slider(value: Binding(get: { Double(store.settings.maxConnections) }, set: { store.settings.maxConnections = Int($0) }), in: 1...60, step: 1)
                        Text("\(store.settings.maxConnections)").frame(width: 28, alignment: .trailing)
                    }
                    Toggle("Mode Cepat", isOn: $store.settings.useFastDownloadMode)
                    Text("Mode Cepat memakai pola lama: satu sesi per segmen di dalam app, tercepat, tapi unduhan berhenti kalau app dimatikan dari switcher dan lanjut lagi saat app dibuka. Mode Latar (saklar mati) memakai sesi background bersama: terus berjalan di background tapi kecepatannya dibatasi sistem. Berlaku untuk unduhan berikutnya — jeda lalu lanjutkan unduhan yang sedang jalan untuk pindah mode.").font(.caption).foregroundStyle(.secondary)
                    Picker("Max concurrent downloads", selection: $store.settings.maxConcurrentDownloads) {
                        ForEach(1...5, id: \.self) { Text("\($0)").tag($0) }
                    }
                    SpeedLimitRow(kbps: $store.settings.speedLimitKBps)
                    Toggle("Start downloads paused", isOn: $store.settings.startPaused)
                    Toggle("Auto-resume on launch", isOn: $store.settings.autoResumeOnLaunch)
                    TextField("User-Agent", text: $store.settings.userAgent)
                }
                Section("Queue & Scheduler") {
                    Toggle("Queue enabled", isOn: $store.settings.queueEnabled)
                    Toggle("Scheduler enabled", isOn: $store.settings.schedulerEnabled)
                    HStack {
                        Text("Start")
                        Spacer()
                        Picker("Jam mulai", selection: $store.settings.schedulerStartHour) {
                            ForEach(0..<24, id: \.self) { Text("\($0)").tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        Text(":")
                        Picker("Menit mulai", selection: $store.settings.schedulerStartMinute) {
                            ForEach(0..<60, id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                    HStack {
                        Text("Stop")
                        Spacer()
                        Picker("Jam berhenti", selection: $store.settings.schedulerStopHour) {
                            ForEach(0..<24, id: \.self) { Text("\($0)").tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        Text(":")
                        Picker("Menit berhenti", selection: $store.settings.schedulerStopMinute) {
                            ForEach(0..<60, id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                    Text("iOS cannot wake the phone or shut it down like the desktop scheduler. The window only gates starting/pausing while the app runs, and background downloads are limited by iOS.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Penyimpanan") {
                    LabeledContent("Cache download", value: formatBytes(cacheBytes))
                    Button("Hapus Cache") {
                        let freed = store.clearDownloadCache()
                        cacheBytes = store.downloadCacheSize()
                        cacheMessage = freed > 0 ? "Cache dibersihkan, \(formatBytes(freed)) dibebaskan." : "Tidak ada cache yang perlu dibersihkan."
                    }
                    if let cacheMessage {
                        Text(cacheMessage).font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Menghapus sisa file sementara (.part dan potongan segmen) dari download yang sudah dihapus atau selesai. File .part milik download yang masih antre, jeda, atau gagal dipertahankan agar bisa dilanjutkan.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if focus == .debrid {
                Section("Debrid — your own keys") {
                    ForEach(DebridService.allCases) { service in
                        debridKeyRow(service)
                    }
                    Text("Keys live only in this device's Keychain — never in the settings file. Debrid is experimental in the desktop app too.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if focus == .network {
                Section("Jaringan") {
                    Toggle("Wi-Fi only (kill-switch approximation)", isOn: $store.settings.wifiOnly)
                    Toggle("Use proxy", isOn: $store.settings.proxyEnabled)
                    Picker("Proxy type", selection: $store.settings.proxyType) { Text("HTTP").tag("HTTP"); Text("SOCKS").tag("SOCKS") }
                    TextField("Proxy host", text: $store.settings.proxyHost)
                    IntField("Proxy port", value: $store.settings.proxyPort, in: 1...65535)
                    TextField("Custom DNS (stored only)", text: $store.settings.customDNS)
                    Text("iOS URLSession cannot override DNS per app, so a custom DNS value is stored for reference only and does not change resolution.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if focus == .appearance {
                Section("Appearance, Language & Scale") {
                    Picker("Theme", selection: $store.settings.themeName) {
                        ForEach(ThemeName.pickerCases) { Text($0.label).tag($0.rawValue) }
                    }
                    Picker("Language", selection: $store.settings.language) {
                        Text("English").tag("en"); Text("Bahasa Indonesia").tag("id"); Text("العربية (RTL)").tag("ar"); Text("Français").tag("fr"); Text("Deutsch").tag("de"); Text("日本語").tag("ja")
                    }
                    Text("The main UI follows the Language choice. Some deep or technical screens are still English; more strings are translated over time.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Notifications & Clipboard") {
                    Toggle("Download notifications", isOn: $store.settings.notificationsEnabled)
                    Toggle("Watch clipboard for links", isOn: $store.settings.clipboardMonitor)
                }
            }
            if focus == .remote {
                Section("Remote control (LAN)") {
                    Toggle("Enable remote control", isOn: $store.settings.remoteControlEnabled)
                    IntField("Port", value: $store.settings.remotePort, in: 1024...65535)
                    if let addr = store.remoteAddress { LabeledContent("Address", value: addr) }
                    if !remoteToken.isEmpty {
                        LabeledContent("Token pairing", value: String(remoteToken.prefix(8)) + "…")
                        // Copy and regenerate are separate full-width
                        // bordered buttons on their OWN rows. They used
                        // to be two plain blue texts sharing one Form
                        // row, and a tap on "Salin token" could land on
                        // the regenerate action instead — same row,
                        // same look, ambiguous hit area. Regenerating
                        // is destructive (it revokes the current
                        // token at once), so it now asks first.
                        Button {
                            UIPasteboard.general.string = remoteToken
                            tokenCopied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { tokenCopied = false }
                        } label: {
                            Label(tokenCopied ? "Tersalin" : "Salin token", systemImage: tokenCopied ? "checkmark" : "doc.on.doc")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        Button(role: .destructive) { showingRegenerateConfirm = true } label: {
                            Label("Token baru", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .confirmationDialog("Buat token baru?", isPresented: $showingRegenerateConfirm) {
                            Button("Buat token baru", role: .destructive) {
                                remoteToken = MJRSecrets.regenerateRemoteToken()
                                tokenCopied = false
                            }
                            Button("Batal", role: .cancel) { }
                        } message: {
                            Text("Token lama langsung tidak berlaku. Buka ulang alamat yang berisi token baru di browser.")
                        }
                        Text("The address above already contains the token. A browser without the correct token gets a 401. A new token takes effect immediately — reopen the address afterwards.").font(.caption).foregroundStyle(.secondary)
                    }
                    Button { showingFileSharing = true } label: { Label("Bagikan berkas via WiFi", systemImage: "qrcode") }
                        .font(.subheadline)
                    Text("Plain HTTP on trusted home Wi-Fi only, while the app is in the foreground. Requests without the pairing token are refused (401).").font(.caption).foregroundStyle(.secondary)
                }
            }
            if focus == .browser {
                Section("Browser — Umum") {
                    Picker("Search engine", selection: $store.browserSettings.searchEngine) {
                        ForEach(SearchEngine.all, id: \.self) { engine in
                            Text(engine).tag(engine)
                        }
                    }
                    Picker("User Agent", selection: $store.browserSettings.userAgentPreset) {
                        ForEach(UserAgentPreset.allCases) { preset in
                            Text(preset.label).tag(preset.rawValue)
                        }
                    }
                    TextField("Home page", text: $store.browserSettings.homePage)
                        .autocapitalization(.none).autocorrectionDisabled()
                }
                Section("Kata Sandi") {
                    NavigationLink("Kata Sandi tersimpan") { PasswordsView() }
                    Text("Username dan kata sandi yang disimpan dari formulir login di browser. Kata sandi hanya tersimpan di Keychain perangkat ini, dan melihat, menyalin, atau mengisinya selalu meminta Face ID (atau kode sandi perangkat).").font(.caption).foregroundStyle(.secondary)
                }
                Section("Browser — AdBlock") {
                    Toggle("Ghostery AdBlock (EasyList + EasyPrivacy)", isOn: $store.browserSettings.adBlockEnabled)
                    Toggle("Custom AdBlock (your URL filters)", isOn: $store.browserSettings.customAdBlockEnabled)
                    Text("Filter kustom dan allowlist diatur di panel perisai di dalam browser. The in-app browser runs both AdBlock lists together and captures downloads straight into the queue.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Browser — Media") {
                    Toggle("Putar di background (termasuk YouTube)", isOn: $store.browserSettings.backgroundPlayback)
                    Toggle("Picture in Picture", isOn: $store.browserSettings.pictureInPicture)
                    Text("Background dan PiP butuh mode audio di sistem; mematikannya mengembalikan perilaku normal browser (media berhenti saat aplikasi ditutup).").font(.caption).foregroundStyle(.secondary)
                    Toggle("Deteksi media otomatis", isOn: $store.browserSettings.mediaDetectionEnabled)
                    Text("Kalau mati, halaman tidak dipindai otomatis dan tombol film tidak muncul. Pindai manual tetap bisa dari menu ⋯ > Cari video & media.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Browser — Konten") {
                    Toggle("Blokir popup", isOn: $store.browserSettings.blockPopups)
                    Toggle("Tampilkan pratinjau link (tekan lama)", isOn: $store.browserSettings.linkPreview)
                    Toggle("Deteksi alamat (buka di Google Maps)", isOn: $store.browserSettings.detectAddresses)
                    Toggle("Web Inspector (periksa dari Safari di Mac)", isOn: $store.browserSettings.webInspector)
                    Toggle("Tampilkan tombol DevTools di browser", isOn: $store.browserSettings.showDevToolsButton)
                    Text("Kalau aktif, tombol DevTools melayang di atas halaman dan entri DevTools muncul di menu ⋯. Panelnya tampil sebagai sheet bawah gaya DevSnoop (Console, Network, Elements, Storage).").font(.caption).foregroundStyle(.secondary)
                    Toggle("Baca meter pakai model 7-segmen", isOn: $store.browserSettings.meterUseModel)
                    Text("Tombol \"Baca meter\" di form inspeksi memakai model khusus digit tujuh segmen sebagai pembaca utama, dengan Vision sebagai pendapat kedua. Kalau mati, hanya Vision yang dipakai. Hasilnya selalu tampil untuk konfirmasi dan dicek AVG sebelum diisi ke form.").font(.caption).foregroundStyle(.secondary)
                    NavigationLink("Lewati timer (mode & auto-klik Get Link)") { TimerBypassMenuView() }
                    Toggle("Tanpa redirect (klik download langsung ke link final)", isOn: $store.browserSettings.noRedirects)
                    Text("Blokir popup menahan jendela yang dibuka script (window.open); tautan yang diketuk tetap dibuka. Lewati timer mempercepat hitung mundur di halaman download sampai 50x (atau mode Resolver — lihat menu) dan mengaktifkan tombol download yang dikunci timer; timer yang ditegakkan server dan verifikasi manusia (mis. Cloudflare) tidak bisa dilewati; kalau hitung mundurnya ternyata dikunci server, bypass berhenti sendiri supaya halaman berjalan normal. Jam halaman dipercepat 50x selama episode countdown (jam virtual) dan kembali normal setelahnya. Tanpa redirect membuat klik tombol download langsung membuka link finalnya dan membuang popup ke situs lain; popup login/pembayaran yang sah bisa ikut tertahan, matikan kalau perlu.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Gestur") {
                    Toggle("Geser tepi back/forward", isOn: $store.browserSettings.gestureEdgeSwipe)
                    Toggle("Tarik reload", isOn: $store.browserSettings.gesturePullRefresh)
                    Toggle("Hard reload", isOn: $store.browserSettings.gestureHardReload)
                    Toggle("Geser pill alamat untuk pindah tab", isOn: $store.browserSettings.gesturePillTabSwipe)
                    // v1.2.42: sembunyikan tab bar saat scroll (khusus
                    // tab Browser, pola pil chrome yang menciut).
                    Toggle("Sembunyikan tab bar saat scroll ke bawah", isOn: $store.browserSettings.autoHideTabBarOnScroll)
                    Text("Hanya di tab Browser: saat halaman di-scroll ke bawah, tab bar meluncur turun dan menghilang seperti pil chrome yang menciut, lalu muncul lagi saat scroll ke atas atau sampai ke atas halaman. Di tab lain tab bar selalu tampil.").font(.caption).foregroundStyle(.secondary)
                    Text("Geser tepi: sapu dari tepi kiri/kanan halaman untuk back/forward di dalam satu tab. Tarik reload: tarik halaman ke bawah untuk memuat ulang. Hard reload: tekan lama tombol reload untuk memuat ulang tanpa cache. Geser pill: sapu kiri/kanan di pill alamat untuk pindah ke tab browser berikutnya/sebelumnya.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if focus == .about {
                Section("About & honest limits") {
                    Text("MJR Browser — iOS port. Original: github.com/anefzaoui/misterdownloadmanager, GPL-3.0, Rust/egui desktop app for Windows/Mac/Linux. This SwiftUI reimplementation keeps the download engine ideas (segmentation, resume, categories, queues, scheduler window, debrid, video grabber, torrent metadata, remote control) within iOS sandbox limits.")
                    Text("Not ported: the desktop browser native-messaging host (the in-app browser captures downloads itself instead), system tray, wake/shutdown, yt-dlp/ffmpeg video processing, 7z/RAR via 7-Zip, MCP server, CLI switches, DHT/uTP/UPnP torrenting and background seeding, screen-reader-perfect desktop menus. Built-in extensions are still in beta: on/off only. Userscripts fully work (create, edit, delete, import). Nothing here pretends the rest work.")
                        .font(.caption).foregroundStyle(.secondary)
                    Link("Original repository", destination: URL(string: "https://github.com/anefzaoui/misterdownloadmanager")!)
                    Link("License: GPL-3.0", destination: URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!)
                }
            }
            }
            .onChange(of: store.settings.language) { _ in store.save() }
            .toolbar {
                ToolbarItem(placement: .principal) { Text(focus?.title ?? "Options") }
                if showsDoneButton {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { store.save(); dismiss() } }
                }
            }
            .onAppear { cacheBytes = store.downloadCacheSize(); remoteToken = MJRSecrets.ensureRemoteToken() }
            .onReceive(store.$settings.dropFirst()) { _ in store.save() }
            .onReceive(store.$browserSettings.dropFirst()) { _ in store.saveBrowserSettings() }
            .scrollContentBackground(.hidden)
            .background(Color.mjrBackground)
            // Pushed slices always show the bar (back button), even
            // when the hub hid it in sheet mode.
            .toolbar(.visible, for: .navigationBar)
            .sheet(isPresented: $showingFileSharing) { FileSharingView().mjrSheetGlass().scrollContentBackground(.hidden) }
    }

    // MARK: - Redesigned hub (focus == nil, v1.0.3)

    /// The app's real short version string, for the header pill, the
    /// identity card, and the footer. Never a hardcoded number.
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// Ikon app yang sedang terpasang (logo BARU dari AppIcon),
    /// dibaca dari berkas ikon di bundle lewat CFBundleIconFiles.
    /// Terverifikasi di IPA 1.0.6: bundle berisi AppIcon60x60@2x.png
    /// dan CFBundleIconFiles = ["AppIcon60x60"]. Aset "Logo" adalah
    /// logo LAMA (Nov 22) — jangan dipakai lagi di kartu ini.
    private var appIconImage: UIImage? {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let name = files.last,
              let image = UIImage(named: name) else { return nil }
        return image
    }

    private struct HubEntry {
        let icon: String
        let tint: Color
        let title: String
        let detail: String
        let focus: SettingsFocus
    }

    private var hubGroups: [(header: String, entries: [HubEntry])] {
        [
            ("PENGATURAN UNDUHAN", [
                HubEntry(icon: "square.and.arrow.down", tint: .mjrAccent, title: "Download", detail: "Koneksi, antrean, scheduler, penyimpanan", focus: .download),
                HubEntry(icon: "key.fill", tint: .mjrSuccess, title: "Debrid", detail: "API Key, status Keychain, & autentikasi", focus: .debrid),
                HubEntry(icon: "globe", tint: .purple, title: "Proxy & DNS", detail: "Konfigurasi server proxy & DNS kustom", focus: .network),
            ]),
            ("PREFERENSI APLIKASI", [
                HubEntry(icon: "paintpalette.fill", tint: .purple, title: "Tampilan & Bahasa", detail: "Tema gelap/terang, bahasa, notifikasi", focus: .appearance),
                HubEntry(icon: "wifi", tint: .mjrWarning, title: "Remote Control", detail: "Kontrol unduhan dari jaringan lokal", focus: .remote),
                HubEntry(icon: "globe", tint: .mjrAccent2, title: "Browser", detail: "AdBlock, media, konten, kata sandi", focus: .browser),
            ]),
            ("INFORMASI & LAINNYA", [
                HubEntry(icon: "info.circle.fill", tint: .gray, title: "Tentang Aplikasi", detail: "Tentang app & batasan", focus: .about),
            ]),
        ]
    }

    private var visibleHubGroups: [(header: String, entries: [HubEntry])] {
        let q = settingsQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return hubGroups }
        return hubGroups.compactMap { group in
            let entries = group.entries.filter {
                $0.title.localizedCaseInsensitiveContains(q) || $0.detail.localizedCaseInsensitiveContains(q)
            }
            guard !entries.isEmpty else { return nil }
            return (header: group.header, entries: entries)
        }
    }

    /// Options hub (focus == nil): search + identity card + grouped
    /// cards instead of one long form. Each row drills into the same
    /// focused slice as before; no setting moved or changed.
    private var settingsHub: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if showsDoneButton {
                    HStack {
                        Label("v\(appVersion)", systemImage: "checkmark.seal.fill")
                            .font(.subheadline)
                            .fontWeight(.medium)
                            .foregroundStyle(Color.mjrAccent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.mjrSurfaceMuted, in: Capsule())
                        Spacer()
                        Text("Pengaturan")
                            .font(.headline)
                        Spacer()
                        Button("Selesai") { store.save(); dismiss() }
                            .font(.headline)
                            .foregroundStyle(Color.mjrAccent)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .background(Color.mjrSurface, in: Capsule())
                            .overlay(Capsule().stroke(Color.mjrBorder, lineWidth: 1))
                    }
                }
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Color.mjrMuted)
                    TextField("Cari pengaturan...", text: $settingsQuery)
                        .font(.body)
                    if !settingsQuery.isEmpty {
                        Button { settingsQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Color.mjrMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.mjrSurfaceMuted, in: Capsule())
                NavigationLink(destination: SettingsView(showsDoneButton: false, focus: .about)) {
                    HStack(spacing: 12) {
                        if let uiImage = appIconImage {
                            Image(uiImage: uiImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 48, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        } else {
                            Image("Logo")
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 48, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("MJR Browser")
                                .font(.headline)
                                .foregroundStyle(Color.primary)
                            Text("Utility Tools")
                                .font(.subheadline)
                                .foregroundStyle(Color.mjrMuted)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.mjrMuted)
                    }
                    .padding(14)
                    .mjrGlassCard(cornerRadius: 20)
                    .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.mjrBorder, lineWidth: 1))
                }
                .buttonStyle(.plain)
                if visibleHubGroups.isEmpty {
                    MJREmptyState(icon: "magnifyingglass", title: "Tidak ditemukan", message: "Tidak ada pengaturan yang cocok dengan pencarian.")
                        .padding(.top, 8)
                } else {
                    ForEach(visibleHubGroups, id: \.header) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.header)
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundStyle(Color.mjrMuted)
                                .padding(.leading, 4)
                            VStack(spacing: 0) {
                                ForEach(Array(group.entries.enumerated()), id: \.element.title) { index, entry in
                                    hubRow(entry)
                                    if index < group.entries.count - 1 {
                                        Divider().padding(.leading, 68)
                                    }
                                }
                            }
                            .mjrGlassCard(cornerRadius: 20)
                            .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.mjrBorder, lineWidth: 1))
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(Color.mjrBackground)
        .toolbar {
            ToolbarItem(placement: .principal) { Text("Pengaturan") }
        }
        .toolbar(showsDoneButton ? .hidden : .visible, for: .navigationBar)
    }

    private func hubRow(_ entry: HubEntry) -> some View {
        NavigationLink(destination: SettingsView(showsDoneButton: false, focus: entry.focus)) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(entry.tint)
                        .frame(width: 40, height: 40)
                    Image(systemName: entry.icon)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .font(.body)
                        .foregroundStyle(Color.primary)
                    Text(entry.detail)
                        .font(.caption)
                        .foregroundStyle(Color.mjrMuted)
                        .lineLimit(2)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.mjrMuted)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        }
        .buttonStyle(.plain)
    }

    /// One debrid service's Keychain row: saved status + edit/save/delete.
    /// `debridTick` is read so the row refreshes after a Keychain write.
    private func debridKeyRow(_ service: DebridService) -> some View {
        _ = debridTick
        let hasKey = MJRSecrets.hasDebridKey(for: service)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(service.rawValue)
                Spacer()
                Text(hasKey ? "Tersimpan" : "Belum diisi")
                    .font(.caption)
                    .foregroundStyle(hasKey ? Color.mjrSuccess : Color.secondary)
                if editingDebrid != service {
                    Button("Ubah") { debridDraft = ""; editingDebrid = service }
                        .font(.subheadline)
                }
            }
            if editingDebrid == service {
                SecureField("API key / token \(service.rawValue)", text: $debridDraft)
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                HStack {
                    Button("Simpan") {
                        MJRSecrets.saveDebridKey(debridDraft, for: service)
                        editingDebrid = nil; debridDraft = ""; debridTick += 1
                    }
                    .disabled(debridDraft.isEmpty)
                    Button("Batal", role: .cancel) { editingDebrid = nil; debridDraft = "" }
                    Spacer()
                    if hasKey {
                        Button("Hapus", role: .destructive) {
                            debridDeleteCandidate = service
                        }
                    }
                }
                .font(.subheadline)
            }
        }
        .confirmationDialog("Hapus kunci \(debridDeleteCandidate?.rawValue ?? "")?", isPresented: Binding(get: { debridDeleteCandidate != nil }, set: { if !$0 { debridDeleteCandidate = nil } }), presenting: debridDeleteCandidate) { service in
            Button("Hapus", role: .destructive) {
                MJRSecrets.deleteDebridKey(for: service)
                editingDebrid = nil; debridTick += 1
            }
            Button("Batal", role: .cancel) {}
        } message: { service in
            Text("Kunci \(service.rawValue) akan dihapus dari Keychain dan tidak bisa dikembalikan.")
        }
    }
}

// MARK: - Downloaded files
// MARK: - My Files: WQFiles-style browser over the app's own sandbox
//
// Merged here (not a separate tab) because it IS the file browser: the same
// Downloads folder, upgraded with WQFiles' Files-tool behaviour — folder
// navigation, sort, in-folder search, largest files, favorites, Get Info,
// Open As (text / plist / hex / SQLite), duplicate, compress, move, import,
// and backups-before-delete with Recently Deleted. Cross-app containers,
// the Apps manager and the cross-app Cache Cleaner are NOT here: they need
// the worse_query sandbox technique (iOS 26–27.3 beta 1, patched in 27.3
// beta 2), which cannot work on this app's iOS 16+ / TrollStore install.

enum WQLocation: String, CaseIterable, Identifiable {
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
    var url: URL {
        let fm = FileManager.default
        switch self {
        case .downloads:
            let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let dir = docs.appendingPathComponent("Downloads", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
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

enum WQSheet: Identifiable {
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

@MainActor
final class WQBrowserState: ObservableObject {
    @Published var path: [URL] = []
    @Published var location: WQLocation = .downloads
    @Published var sort: WQSort = .name
    @Published var ascending = true
    @Published var searchText = ""
    @Published var selection = Set<URL>()
    @Published var moveItems: [URL]?
    @Published var previewURL: URL?
    @Published var sheet: WQSheet?
    @Published var refreshTick = 0
    @Published var renameTarget: URL?
    @Published var renameText = ""
    @Published var pendingDelete: URL?
    @Published var pendingDeleteMany: [URL]?
    @Published var pendingExtract: URL?
    @Published var showCreateFolder = false
    @Published var newFolderName = ""
    @Published var showImporter = false
    @Published var notice: String?

    func bump() { refreshTick += 1 }
    func currentDir(root: URL) -> URL { path.last ?? root }

    func delete(_ url: URL) {
        WQBackups.backup(url)
        do {
            try WQRemoval.remove(url)
        } catch {
            // Surface the failure with its code, failing path and
            // underlying error: the bare localizedDescription alone
            // ("invalid file name") did not say WHICH item failed.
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

struct DownloadedFilesView: View {
    @EnvironmentObject var store: DownloadStore
    @StateObject private var browser = WQBrowserState()
    var body: some View {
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

struct WQDirView: View {
    let dir: URL
    let root: URL
    @ObservedObject var browser: WQBrowserState
    @EnvironmentObject var store: DownloadStore
    @Environment(\.editMode) private var editMode
    private var isEditing: Bool { editMode?.wrappedValue == .active }
    /// Filter jenis file dari chip (Media/Arsip): folder selalu
    /// lolos supaya navigasi tidak putus.
    @State private var kindFilter: WQKindFilter?

    private enum WQKindFilter {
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

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                // Subjudul: jumlah + ruang kosong perangkat.
                Text(isRoot ? "\(folderCount) Folder • \(formatBytes(freeSpaceBytes)) Tersedia" : "\(items.count) Item • \(formatBytes(freeSpaceBytes)) Tersedia")
                    .font(.subheadline).foregroundStyle(.secondary)
                if isRoot {
                    storageCard
                }
                // Cari di dalam folder ini (menggantikan .searchable).
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Cari folder atau file…", text: $browser.searchText)
                        .autocapitalization(.none).autocorrectionDisabled()
                    if !browser.searchText.isEmpty {
                        Button { browser.searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Color.mjrSurfaceMuted, in: Capsule())
                // Chip lokasi + jenis file. Chip lokasi pindah ke
                // akar lokasi itu; chip jenis memfilter daftar file
                // di folder ini (folder selalu tampil).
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
                // Kepala daftar + pil urutan.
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
                        .background(Color.mjrSurface, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.mjrBorder, lineWidth: 1))
                    }
                }
                if items.isEmpty {
                    MJREmptyState(icon: "folder", title: "Folder kosong", message: "File hasil download dan file yang diimpor muncul di sini.")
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
        .navigationBarTitleDisplayMode(.large)
        .background(Color.mjrBackground)
        .safeAreaInset(edge: .top) {
            if !browser.path.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        MJRChip(title: browser.location.label, selected: false) { browser.path.removeAll() }
                        ForEach(browser.path.indices, id: \.self) { i in
                            MJRChip(title: browser.path[i].lastPathComponent, selected: i == browser.path.count - 1) {
                                browser.path = Array(browser.path.prefix(i + 1))
                            }
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                }
                .background(Color.mjrBackground)
            }
        }
        .onChange(of: isEditing) { editing in
            // A stale selection must never block taps: leaving Edit mode clears it.
            if !editing { browser.selection.removeAll() }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    withAnimation { editMode?.wrappedValue = isEditing ? .inactive : .active }
                } label: {
                    Text(isEditing ? "Selesai" : "Edit")
                        .font(.subheadline).fontWeight(.medium)
                        .foregroundStyle(Color.mjrAccent)
                        .padding(.horizontal, 14).padding(.vertical, 7)
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button("Folder baru") { browser.showCreateFolder = true }
                    Button("Impor file…") { browser.showImporter = true }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.mjrAccent)
                        .frame(width: 34, height: 34)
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
                    Button("Impor file…") { browser.showImporter = true }
                    Divider()
                    Picker("Lokasi", selection: $browser.location) {
                        ForEach(WQLocation.allCases) { Text($0.label).tag($0) }
                    }
                    Button("Cadangan & Baru dihapus") { browser.sheet = .backups }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.mjrAccent)
                        .frame(width: 34, height: 34)
                }
            }
        }
        .onChange(of: browser.location) { _ in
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

    /// Kartu penyimpanan perangkat: total + kosong dari atribut
    /// filesystem (angka nyata), bilah terpakai, tiga statistik.
    private var storageCard: some View {
        let used = max(0, totalSpaceBytes - freeSpaceBytes)
        let fraction = totalSpaceBytes > 0 ? Double(used) / Double(totalSpaceBytes) : 0
        return VStack(alignment: .leading, spacing: 10) {
            Text("Penyimpanan Perangkat").font(.headline)
            Text("\(formatBytes(freeSpaceBytes)) Tersedia dari \(formatBytes(totalSpaceBytes))")
                .font(.subheadline).foregroundStyle(.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.mjrSurfaceMuted)
                    Capsule()
                        .fill(LinearGradient(colors: [Color.mjrAccent, Color.mjrAccent2], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(0, geo.size.width * fraction))
                }
            }
            .frame(height: 8)
            HStack {
                storageStat(label: "Total Folder", value: "\(folderCount)")
                Spacer()
                storageStat(label: "Ukuran", value: formatBytes(folderTotalBytes))
                Spacer()
                storageStat(label: "Bebas", value: formatBytes(freeSpaceBytes))
            }
        }
        .padding(16)
        .mjrGlassCard(cornerRadius: 20)
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Color.mjrBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.05), radius: 6, y: 2)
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
            .background(selected ? Color.mjrAccent : Color.mjrSurface, in: Capsule())
            .foregroundStyle(selected ? .white : Color.primary)
            .overlay(Capsule().strokeBorder(Color.mjrBorder.opacity(selected ? 0 : 1), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func row(_ url: URL, isFavorite: Bool) -> some View {
        let isDir = wqIsDirectory(url)
        return Group {
            if isDir {
                // Folders navigate on tap, always — via the path, not a
                // NavigationLink, so List selection can never swallow the tap.
                // In Edit mode the same tap toggles selection instead.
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
            if ["js", "mjs", "txt"].contains(url.pathExtension.lowercased()) {
                Button("Impor sebagai userscript") { importAsUserscript(url) }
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
                if ArchiveExtractor.isSupportedArchive(url.lastPathComponent) {
                    Button("Ekstrak di sini") { browser.pendingExtract = url }
                }
            }
            Button("Ubah nama") { browser.renameTarget = url; browser.renameText = url.lastPathComponent }
            Button("Hapus", role: .destructive) { browser.pendingDelete = url }
        }
    }

    /// Imports a script file already in My Files as a browser userscript,
    /// without going through the document picker.
    private func importAsUserscript(_ url: URL) {
        guard let data = try? Data(contentsOf: url),
              let source = BrowserExtension.decodeScript(data),
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            browser.notice = "File kosong atau bukan teks."
            return
        }
        browser.notice = store.importUserscript(source: source, fileName: url.lastPathComponent)
    }

    /// Kartu baris ala mockup: ubin ikon, nama + metadata
    /// (jumlah isi folder / ukuran file + tanggal diubah), menu
    /// "•••", chevron untuk folder, pratinjau untuk file.
    private func rowLabel(_ url: URL, isDir: Bool) -> some View {
        let selected = browser.selection.contains(url)
        return HStack(spacing: 12) {
            if isEditing {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .font(.title3)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.mjrSurfaceMuted)
                    .frame(width: 52, height: 52)
                if isDir {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(LinearGradient(colors: [Color.mjrAccent, Color.indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                } else {
                    Image(systemName: iconFor(url))
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(DownloadCategory.from(fileName: url.lastPathComponent, mime: nil).mjrTint)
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
                    if ArchiveExtractor.isSupportedArchive(url.lastPathComponent) {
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
                    .background(Color.mjrSurfaceMuted, in: Circle())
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
        .background(selected && isEditing ? Color.mjrAccent.opacity(0.08) : Color.mjrSurface, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(selected && isEditing ? Color.mjrAccent : Color.mjrBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.04), radius: 4, y: 1)
        .contentShape(RoundedRectangle(cornerRadius: 20))
    }

    private func rowMeta(_ url: URL, isDir: Bool) -> String {
        let date = modifiedLabel(url)
        if isDir {
            let count = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil))?.count ?? 0
            return "Folder • \(count) item • Diubah \(date)"
        }
        return "\(formatBytes(wqFileSize(url))) • Diubah \(date)"
    }

    private func modifiedLabel(_ url: URL) -> String {
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "Hari ini, \(time)" }
        if calendar.isDateInYesterday(date) { return "Kemarin, \(time)" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private func iconFor(_ url: URL) -> String {
        DownloadCategory.from(fileName: url.lastPathComponent, mime: nil).systemImage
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
            try WQZip.compress(urls, to: dest)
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
}

// MARK: - Video / gallery grabber
struct VideoGrabberView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    @State private var pageURL = ""
    @State private var results: [GrabbedMedia] = []
    @State private var busy = false
    @State private var message = ""
    var body: some View {
        NavigationStack {
            Form {
                Section("Page") {
                    TextField("https://example.com/page-with-video", text: $pageURL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Fetch page & find media") { Task { await fetch() } }.disabled(busy || pageURL.isEmpty)
                    Text("Direct video/image links found in the page HTML. Sites using JS players or DRM will usually return nothing here — that is an iOS limitation without yt-dlp, not a silent failure.").font(.caption).foregroundStyle(.secondary)
                    Text("Tips: buka Instagram, Facebook, atau sosmed lain di tab Browser — kalau ada video/gambar yang bisa diunduh, tombol film muncul otomatis di atas address bar, tanpa tempel URL di sini.").font(.caption).foregroundStyle(.secondary)
                }
                if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary) }
                Section("Found (\(results.count))") {
                    ForEach(results) { media in
                        HStack {
                            Image(systemName: media.kind == .image ? "photo" : "film")
                            VStack(alignment: .leading) {
                                Text(media.label).font(.headline)
                                Text(media.url).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            Button("Add") { _ = store.addItem(urlString: media.url) }
                                .buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                }
            }
            .navigationTitle("Video Grabber")
            .scrollContentBackground(.hidden)
            .background(Color.mjrBackground)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }
    private func fetch() async {
        busy = true; defer { busy = false }
        guard let url = URL(string: pageURL.trimmingCharacters(in: .whitespacesAndNewlines)) else { message = "URL tidak valid."; return }
        do {
            let html = try await VideoGrabber.fetchPage(url: url, settings: store.settings)
            results = VideoGrabber.extract(from: html, baseURL: url)
            message = results.isEmpty ? "No direct media links found in this page's HTML." : ""
        } catch { message = "Gagal: \(error.localizedDescription)" }
    }
}

// MARK: - Detected media sheet (automatic page scan)

/// Media the browser detected on the open page: direct files go to
/// the normal segmented queue, blob: videos are streamed out of the
/// page, HLS playlists are concatenated. DRM/encrypted streams never
/// appear here — iOS cannot download those, and that is stated
/// instead of faked.
struct DetectedMediaView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    @ObservedObject var session: BrowserSession
    var pageURL: String
    @State private var downloaded: Set<UUID> = []
    @State private var busy: Set<UUID> = []
    @State private var note = ""
    @State private var filter: Filter = .all

    private enum Filter: Hashable {
        case all, video, image, audio
    }

    private var filteredMedia: [GrabbedMedia] {
        switch filter {
        case .all: return session.detectedMedia
        case .video: return session.detectedMedia.filter { $0.kind == .video || $0.kind == .playlist || $0.kind == .dash || $0.kind == .youtube }
        case .image: return session.detectedMedia.filter { $0.kind == .image }
        case .audio: return session.detectedMedia.filter { $0.kind == .audio }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Jenis media", selection: $filter) {
                        Text("Semua").tag(Filter.all)
                        Text("Video").tag(Filter.video)
                        Text("Gambar").tag(Filter.image)
                        Text("Musik").tag(Filter.audio)
                    }
                    .pickerStyle(.segmented)
                    Text("Tombol film muncul otomatis kalau halaman yang dibuka memuat video atau gambar yang bisa diunduh — Instagram, Facebook, X, TikTok, YouTube, dan situs lain. Login dulu di halaman itu kalau kontennya butuh login, lalu pindai ulang. Stream terenkripsi (DRM) tidak bisa diunduh di iOS dan tidak akan muncul di sini. Video YouTube yang link-nya terenkripsi juga tidak muncul; link yang muncul cepat kedaluwarsa, jadi unduh segera.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
                }
                Section("Ditemukan (\(filteredMedia.count))") {
                    if filteredMedia.isEmpty {
                        Text(session.detectedMedia.isEmpty
                            ? "Belum ada media terdeteksi di halaman ini."
                            : "Tidak ada media jenis ini di halaman ini.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(filteredMedia) { media in
                        HStack(spacing: 10) {
                            thumb(for: media)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(media.label).font(.subheadline).lineLimit(1)
                                Text(kindText(for: media)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                if let q = queueItem(for: media), q.state == .failed, let err = q.errorMessage, !err.isEmpty {
                                    Text(err).font(.caption).foregroundStyle(.red).lineLimit(2)
                                }
                            }
                            Spacer()
                            if let q = queueItem(for: media), q.state == .downloading || q.state == .queued || q.state == .paused || q.state == .verifying {
                                VStack(alignment: .trailing, spacing: 2) {
                                    ProgressView(value: q.progress).frame(width: 60)
                                    Text(queueStatusText(for: q)).font(.caption2).foregroundStyle(.secondary)
                                }
                            } else if busy.contains(media.id) {
                                if let progress = session.blobProgress[media.id.uuidString], progress > 0 {
                                    ProgressView(value: progress).frame(width: 60)
                                } else {
                                    ProgressView().controlSize(.small)
                                }
                            } else if downloaded.contains(media.id) || queueItem(for: media)?.state == .completed {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            } else {
                                Button("Unduh") { download(media) }
                                    .buttonStyle(.bordered).controlSize(.small)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Media di halaman ini")
            .scrollContentBackground(.hidden)
            .background(Color.mjrBackground)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Tutup") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Pindai ulang") { session.scanMedia() }
                }
            }
        }
    }

    private func kindText(for media: GrabbedMedia) -> String {
        let kind: String
        switch media.kind {
        case .video: kind = "Video"
        case .playlist: kind = "HLS playlist"
        case .audio: kind = "Audio"
        case .image: kind = "Gambar"
        case .dash: kind = "DASH manifest"
        case .youtube: kind = "Video YouTube"
        }
        if media.isBlob { return "\(kind) · dari halaman (blob)" }
        return "\(kind) · \(URL(string: media.url)?.host ?? media.url)"
    }

    @ViewBuilder
    private func thumb(for media: GrabbedMedia) -> some View {
        let thumbURL: URL? = {
            if media.kind == .image { return URL(string: media.url) }
            if let t = media.thumbURL { return URL(string: t) }
            return nil
        }()
        if let thumbURL {
            AsyncImage(url: thumbURL) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    Color(.secondarySystemBackground)
                }
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            Image(systemName: media.kind == .image ? "photo" : "film")
                .foregroundStyle(.secondary)
                .frame(width: 48, height: 48)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// A row the player itself fetched for the same format carries
    /// the session proof (pot) in its URL; an extracted row for the
    /// same itag does not, and googlevideo rejects it on the first
    /// request even when freshly extracted. Prefer the player-solved
    /// row when one is in the detected list.
    private func potPreferredMedia(for media: GrabbedMedia) -> GrabbedMedia {
        guard media.kind == .youtube, !media.url.contains("pot="),
              let itag = Self.itagOf(media.url) else { return media }
        for other in session.detectedMedia where other.kind == .youtube && other.url.contains("pot=") {
            guard Self.itagOf(other.url) == itag else { continue }
            var copy = other
            // Keep the tapped row's id: busy/downloaded bookkeeping
            // in download() is keyed by it, and the copy is local to
            // this download only (never inserted into detectedMedia).
            copy.id = media.id
            if copy.audioURL == nil { copy.audioURL = media.audioURL }
            if copy.videoTitle == nil { copy.videoTitle = media.videoTitle }
            return copy
        }
        return media
    }

    private static func itagOf(_ urlString: String) -> String? {
        URLComponents(string: urlString)?.queryItems?.first(where: { $0.name == "itag" })?.value
    }

    /// The store item this row queued (video URL first, then its
    /// paired audio URL), newest first — so the row shows the live
    /// download progress instead of a premature checkmark.
    private func queueItem(for media: GrabbedMedia) -> DownloadItem? {
        // Match the row's own URL only. Falling back to the audio
        // URL made every video row of one video show the completed
        // audio item's state (green checkmark) when the music
        // finished, although no video file was saved.
        store.items.last(where: { $0.url == media.url })
    }

    private func queueStatusText(for item: DownloadItem) -> String {
        switch item.state {
        case .queued: return item.totalBytes == nil ? "Antre…" : "\(Int(item.progress * 100))%"
        case .paused: return "Jeda \(Int(item.progress * 100))%"
        default: return "\(Int(item.progress * 100))%"
        }
    }

    private func fileName(for media: GrabbedMedia) -> String {
        // YouTube: the file takes the page-supplied video title itself
        // ("Judul Video.mp4" / "Judul Video.m4a") — no quality suffix,
        // no timestamp name — so the saved file matches the name on
        // YouTube. The signed URL itself carries no file name at all.
        if (media.kind == .youtube || media.label == "YouTube Audio"),
           let title = media.videoTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            let stem = DownloadStore.cleanFileName(title)
            let short = String(stem.prefix(60))
            let ext = media.kind == .audio ? "m4a" : "mp4"
            if !short.isEmpty { return "\(short).\(ext)" }
        }
        if let raw = URL(string: media.url)?.lastPathComponent,
           !raw.isEmpty, raw != "/", raw.contains(".") {
            let base = raw.split(separator: "?").first.map(String.init) ?? raw
            let cleaned = DownloadStore.cleanFileName(base.removingPercentEncoding ?? base)
            // Keep a readable server file name, but never the opaque
            // CDN id: Facebook/Instagram serve files under a 100-char
            // base64-ish token (AQP9sW7txvxVR9D...) that tells the
            // user nothing in Downloads. Those get a friendly name.
            if !isOpaqueFileName(cleaned) { return cleaned }
        }
        return friendlyName(kind: media.kind, urlString: media.url)
    }

    /// A stem of 32+ characters made only of letters, digits, "-" and
    /// "_" with no readable word in it — a hash or CDN id, not a name.
    private func isOpaqueFileName(_ name: String) -> Bool {
        let stem = (name as NSString).deletingPathExtension
        guard stem.count >= 32 else { return false }
        return stem.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// Human-readable name: "<site>-<jenis>-<waktu>.<ext>", e.g.
    /// "facebook-video-20261129-100530.mp4". The extension comes
    /// from the URL when it carries a real one.
    private func friendlyName(kind: GrabbedMedia.Kind, urlString: String) -> String {
        let urlExt = URL(string: urlString)?.pathExtension.lowercased() ?? ""
        let knownExts = ["mp4", "webm", "mov", "m4v", "mp3", "m4a", "jpg", "jpeg", "png", "webp", "ogg"]
        let fallbackExt: String
        let kindWord: String
        switch kind {
        case .video, .playlist, .dash, .youtube: fallbackExt = kind == .playlist ? "ts" : "mp4"; kindWord = "video"
        case .audio: fallbackExt = "m4a"; kindWord = "musik"
        case .image: fallbackExt = "jpg"; kindWord = "gambar"
        }
        let ext = knownExts.contains(urlExt) ? (urlExt == "jpeg" ? "jpg" : urlExt) : fallbackExt
        let host = URL(string: pageURL)?.host ?? ""
        let site = host.replacingOccurrences(of: "www.", with: "").split(separator: ".").first.map(String.init) ?? "media"
        let stamp = Self.fileNameTimestamp.string(from: Date())
        return "\(site)-\(kindWord)-\(stamp).\(ext)"
    }

    private static let fileNameTimestamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    private func download(_ media: GrabbedMedia) {
        guard !busy.contains(media.id) else { return }
        busy.insert(media.id)
        note = ""
        Task {
            var ok = false
            var fail = ""
            // Queued (not finished) downloads report their live
            // progress through the store item instead of the
            // premature checkmark below.
            var queued = false
            if media.isBlob {
                if let data = await session.fetchBlobMedia(media) {
                    let name = store.uniqueDownloadFileName(fileName(for: media))
                    let dest = store.downloadsDir.appendingPathComponent(name)
                    do {
                        try data.write(to: dest)
                        await MainActor.run { store.registerCompletedFile(at: dest, sourceURL: media.url, fileName: name) }
                        ok = true
                    } catch {
                        fail = "Gagal menyimpan file."
                    }
                } else {
                    fail = "Gagal mengambil media dari halaman (mungkin tautannya sudah kedaluwarsa — muat ulang halamannya lalu pindai ulang)."
                }
            } else if media.kind == .youtube {
                // YouTube: prefer the player-solved URL for the same
                // format (it carries the session proof; extracted
                // URLs do not and googlevideo 403s them outright).
                let media = potPreferredMedia(for: media)
                // Adaptive formats arrive as video-only + audio-only
                // and are muxed first like DASH, falling back to two
                // separate queued files when the mux fails. The
                // signed URLs expire within minutes, so both paths
                // start now.
                if let audioString = media.audioURL,
                   let videoURL = URL(string: media.url),
                   let audioURL = URL(string: audioString) {
                    var muxed = false
                    // 1) In-page fetch: the request travels exactly as
                    // the player's own (page session + proof), which
                    // out-of-page requests lack — googlevideo rejects
                    // those even when the link is fresh.
                    do {
                        if let vData = await session.fetchBlobMedia(media),
                           let aData = await session.fetchBlobMedia(GrabbedMedia(url: audioString, kind: .youtube, label: media.label)) {
                            // Real extensions, not ".tmp": AVFoundation
                            // identifies the container from the extension
                            // and throws "Tidak Dapat Membuka" on a .tmp
                            // file even when the bytes are valid MP4.
                            // YouTube rows are H.264 video + AAC audio
                            // (v1.0.83 hides VP9/AV1 rows), so .mp4/.m4a.
                            let tmp = FileManager.default.temporaryDirectory
                            let vFile = tmp.appendingPathComponent(UUID().uuidString + ".mp4")
                            let aFile = tmp.appendingPathComponent(UUID().uuidString + ".m4a")
                            try vData.write(to: vFile)
                            try aData.write(to: aFile)
                            let name = store.uniqueDownloadFileName(fileName(for: media))
                            let dest = store.downloadsDir.appendingPathComponent(name)
                            try await MediaMuxer.muxOrTranscode(videoFile: vFile, audioFile: aFile, outputFile: dest)
                            try? FileManager.default.removeItem(at: vFile)
                            try? FileManager.default.removeItem(at: aFile)
                            await MainActor.run { store.registerCompletedFile(at: dest, sourceURL: media.url, fileName: name) }
                            muxed = true
                        } else {
                            // fetchBlobMedia returns nil instead of
                            // throwing when the page fetch yields
                            // nothing — previously silent, so a failed
                            // in-page attempt left no trace at all.
                            MJRLog("[YT] in-page fetch kosong (video/audio tidak didapat dari halaman)")
                        }
                    } catch {
                        MJRLog("[YT] mux gagal (in-page): \(error.localizedDescription)")
                        muxed = false
                    }
                    // 2) Direct download + mux, as before. The PO
                    // token rides as pot= on both track requests;
                    // a failed mint falls back to no token, exactly
                    // like the pre-token behaviour.
                    if !muxed {
                        var poToken: String?
                        var videoID: String?
                        if let pageURL = URL(string: pageURL),
                           let vid = YouTubeExtraction.videoID(from: pageURL) {
                            videoID = vid
                            do {
                                poToken = try await PoTokenService.shared.token(for: vid)
                                MJRLog("[PO] mint ok len=\(poToken?.count ?? 0) (mux) videoID=\(vid)")
                            } catch {
                                MJRLog("[PO] mint gagal (mux) (\(error.localizedDescription)), lanjut tanpa token videoID=\(vid)")
                                poToken = nil
                            }
                        }
                        do {
                            let vFile = try await MediaMuxer.downloadFile(url: videoURL, referer: pageURL, userAgent: store.settings.userAgent, poToken: poToken, videoID: videoID)
                            let aFile = try await MediaMuxer.downloadFile(url: audioURL, referer: pageURL, userAgent: store.settings.userAgent, poToken: poToken, videoID: videoID)
                            let name = store.uniqueDownloadFileName(fileName(for: media))
                            let dest = store.downloadsDir.appendingPathComponent(name)
                            try await MediaMuxer.muxOrTranscode(videoFile: vFile, audioFile: aFile, outputFile: dest)
                            try? FileManager.default.removeItem(at: vFile)
                            try? FileManager.default.removeItem(at: aFile)
                            await MainActor.run { store.registerCompletedFile(at: dest, sourceURL: media.url, fileName: name) }
                            muxed = true
                        } catch {
                            MJRLog("[YT] mux gagal (direct): \(error.localizedDescription)")
                            muxed = false
                        }
                    }
                    if muxed {
                        ok = true
                        await MainActor.run {
                            busy.remove(media.id)
                            downloaded.insert(media.id)
                            note = ""
                        }
                        return
                    }
                    await MainActor.run {
                        _ = store.addItem(urlString: media.url, fileName: store.uniqueDownloadFileName(fileName(for: media)), referer: pageURL)
                        // The separate audio file takes the video title
                        // too ("Judul Video.m4a"), never the timestamp
                        // fallback name ("m-musik-...").
                        let audioMedia = GrabbedMedia(url: audioString, kind: .audio, label: "YouTube Audio", videoTitle: media.videoTitle)
                        _ = store.addItem(urlString: audioString, fileName: store.uniqueDownloadFileName(fileName(for: audioMedia)), referer: pageURL)
                    }
                    ok = true
                    await MainActor.run {
                        busy.remove(media.id)
                        note = "Video & audio YouTube masuk antrean terpisah — penggabungan gagal, coba unduh ulang."
                    }
                    return
                }
                // Progressive formats are one file: try the in-page
                // fetch first (same session proof), queue on failure.
                if let data = await session.fetchBlobMedia(media) {
                    let name = store.uniqueDownloadFileName(fileName(for: media))
                    let dest = store.downloadsDir.appendingPathComponent(name)
                    do {
                        try data.write(to: dest)
                        await MainActor.run { store.registerCompletedFile(at: dest, sourceURL: media.url, fileName: name) }
                        ok = true
                    } catch {
                        fail = "Gagal menyimpan file."
                    }
                } else {
                    await MainActor.run { _ = store.addItem(urlString: media.url, fileName: fileName(for: media), referer: pageURL) }
                    ok = true
                    queued = true
                }
            } else if media.kind == .dash {
                // Facebook/Instagram DASH: video and audio are separate
                // Representations. First try the native mux (the
                // console scripts' FFmpeg.wasm step, done here with
                // AVFoundation passthrough): one combined .mp4 in
                // Downloads. If anything in that chain fails, fall
                // back to queueing the best video + audio as two
                // separate downloads, as before.
                let reps = await session.fetchDashRepresentations(media)
                let videos = reps.filter { $0.isVideo }.sorted { ($0.height, $0.bandwidth) > ($1.height, $1.bandwidth) }
                let audios = reps.filter { $0.isAudio }.sorted { $0.bandwidth > $1.bandwidth }
                guard !reps.isEmpty else {
                    fail = "Manifest DASH tidak berisi link video langsung (BaseURL). Coba putar videonya dulu lalu pindai ulang."
                    await MainActor.run { busy.remove(media.id); note = fail }
                    return
                }
                var muxed = false
                if let v = videos.first, let a = audios.first,
                   let videoURL = URL(string: v.url), let audioURL = URL(string: a.url) {
                    do {
                        let vFile = try await MediaMuxer.downloadFile(url: videoURL, referer: pageURL, userAgent: store.settings.userAgent)
                        let aFile = try await MediaMuxer.downloadFile(url: audioURL, referer: pageURL, userAgent: store.settings.userAgent)
                        let name = store.uniqueDownloadFileName(friendlyName(kind: .dash, urlString: media.url))
                        let dest = store.downloadsDir.appendingPathComponent(name)
                        try await MediaMuxer.mux(videoFile: vFile, audioFile: aFile, outputFile: dest)
                        try? FileManager.default.removeItem(at: vFile)
                        try? FileManager.default.removeItem(at: aFile)
                        await MainActor.run { store.registerCompletedFile(at: dest, sourceURL: media.url, fileName: name) }
                        muxed = true
                    } catch {
                        MJRLog("[DASH] mux gagal: \(error.localizedDescription)")
                        muxed = false
                    }
                }
                if muxed {
                    ok = true
                    await MainActor.run {
                        busy.remove(media.id)
                        downloaded.insert(media.id)
                        note = ""
                    }
                    return
                }
                await MainActor.run {
                    if let v = videos.first {
                        _ = store.addItem(urlString: v.url, fileName: store.uniqueDownloadFileName(friendlyName(kind: .video, urlString: v.url)), referer: pageURL)
                    }
                    if let a = audios.first {
                        _ = store.addItem(urlString: a.url, fileName: store.uniqueDownloadFileName(friendlyName(kind: .audio, urlString: a.url)), referer: pageURL)
                    }
                    if videos.first == nil, let only = reps.first {
                        _ = store.addItem(urlString: only.url, fileName: store.uniqueDownloadFileName(fileName(for: media)), referer: pageURL)
                    }
                }
                ok = true
                await MainActor.run {
                    busy.remove(media.id)
                    note = videos.first != nil && audios.first != nil
                        ? "Video & audio DASH masuk antrean terpisah — penggabungan gagal, coba unduh ulang."
                        : ""
                }
                return
            } else if media.kind == .playlist, let playlistURL = URL(string: media.url) {
                let name = store.uniqueDownloadFileName(fileName(for: media))
                let dest = store.downloadsDir.appendingPathComponent(name)
                do {
                    try await VideoGrabber.downloadHLS(playlistURL: playlistURL, destination: dest, settings: store.settings, onProgress: nil)
                    await MainActor.run { store.registerCompletedFile(at: dest, sourceURL: media.url, fileName: name) }
                    ok = true
                } catch {
                    fail = error.localizedDescription
                }
            } else {
                // Direct rows (video/image/audio): googlevideo URLs
                // go through the page session first, like the YouTube
                // rows — the same first-request 403 hits them too.
                let host = URL(string: media.url)?.host ?? ""
                if host.hasSuffix("googlevideo.com"),
                   let data = await session.fetchBlobMedia(media) {
                    let name = store.uniqueDownloadFileName(fileName(for: media))
                    let dest = store.downloadsDir.appendingPathComponent(name)
                    do {
                        try data.write(to: dest)
                        await MainActor.run { store.registerCompletedFile(at: dest, sourceURL: media.url, fileName: name) }
                        ok = true
                    } catch {
                        fail = "Gagal menyimpan file."
                    }
                } else {
                    await MainActor.run { _ = store.addItem(urlString: media.url, fileName: fileName(for: media), referer: pageURL) }
                    ok = true
                    queued = true
                }
            }
            await MainActor.run {
                busy.remove(media.id)
                if ok && !queued { downloaded.insert(media.id) } else { note = fail }
            }
        }
    }
}

// MARK: - Torrent add
struct TorrentAddView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    @State private var magnet = ""
    @State private var info: TorrentInfo?
    @State private var peers: [TorrentClient.Peer] = []
    @State private var message = ""
    @State private var busy = false
    @State private var progress: Double = 0
    @State private var downloadTask: Task<Void, Never>?
    @State private var showImporter = false
    @State private var selectedFiles: Set<UUID> = []

    var body: some View {
        NavigationStack {
            Form {
                Section("Add torrent") {
                    TextField("magnet:?xt=urn:btih:…", text: $magnet)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Parse magnet") { parseMagnet() }
                    Button("Import .torrent file…") { showImporter = true }
                    Text("Magnet links without a .torrent file cannot fetch metadata on iOS here (no DHT/magnet metadata exchange). Paste a magnet to see its hash/trackers, or import a .torrent file to download.").font(.caption).foregroundStyle(.secondary)
                }
                if let info {
                    Section("Torrent") {
                        LabeledContent("Name", value: info.name)
                        LabeledContent("Size", value: formatBytes(info.totalLength))
                        LabeledContent("Pieces", value: "\(info.pieces.count) × \(formatBytes(info.pieceLength))")
                        LabeledContent("Tracker", value: info.announce)
                        if let c = info.comment { LabeledContent("Comment", value: c) }
                        LabeledContent("Single file", value: info.isSingleFile ? "Yes" : "No — metadata only")
                    }
                    Section("Files") {
                        ForEach(info.files) { file in
                            Toggle(isOn: Binding(get: { selectedFiles.contains(file.id) || info.files.count == 1 }, set: { on in if on { selectedFiles.insert(file.id) } else { selectedFiles.remove(file.id) } })) {
                                VStack(alignment: .leading) { Text(file.path).lineLimit(2); Text(formatBytes(file.length)).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    Section("Peers") {
                        Button("Announce to tracker") { Task { await announce() } }.disabled(busy)
                        ForEach(peers.prefix(20), id: \.self) { peer in Text("\(peer.host):\(peer.port)").font(.caption.monospaced()) }
                        if peers.isEmpty { Text("No peers yet — announce first.").font(.caption).foregroundStyle(.secondary) }
                    }
                    Section("Download") {
                        if progress > 0 { ProgressView(value: progress) }
                        Button("Download via peers (experimental, sequential)") { downloadTask = Task { await download() } }.disabled(busy || !info.isSingleFile)
                        // Batal membersihkan koneksi peer lewat
                        // pembatalan Task (audit M12): file parsial
                        // tetap di disk dan dilanjutkan dari piece
                        // terverifikasi saat Download ditekan lagi.
                        if busy {
                            Button("Batalkan Download", role: .destructive) { downloadTask?.cancel() }.disabled(downloadTask == nil)
                        }
                        if !info.isSingleFile { Text("Multi-file byte download is not supported in this port; file list + metadata above are the honest scope.").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
            .navigationTitle("Add Torrent")
            .scrollContentBackground(.hidden)
            .background(Color.mjrBackground)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data], allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first {
                    _ = url.startAccessingSecurityScopedResource()
                    defer { url.stopAccessingSecurityScopedResource() }
                    if let data = try? Data(contentsOf: url) {
                        do {
                            info = try TorrentClient.parseTorrent(data: data)
                            selectedFiles = Set(info?.files.map { $0.id } ?? [])
                            message = ""
                        } catch { message = "Parse gagal: \(error.localizedDescription)" }
                    }
                }
            }
        }
    }

    private func parseMagnet() {
        guard let parsed = TorrentClient.parseMagnet(magnet.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            message = "Magnet tidak valid / tidak ada info-hash."; return
        }
        message = "Magnet hash: \(parsed.infoHash.map { String(format: "%02x", $0) }.joined()) — metadata fetch (DHT) tidak didukung, import .torrent untuk download."
        if let name = parsed.name {
            info = TorrentInfo(name: name, announce: parsed.trackers.first ?? "", announceList: parsed.trackers, infoHash: parsed.infoHash, pieceLength: 0, pieces: [], totalLength: 0, files: [], isSingleFile: true)
        }
    }

    private func announce() async {
        guard let info else { return }
        busy = true; defer { busy = false }
        var peerID = Data("MJR-IOS-".utf8); peerID.append(Data((0..<12).map { _ in UInt8.random(in: 0...9) + 48 }))
        do { peers = try await TorrentClient.announce(info: info, peerID: peerID, port: 6881, left: info.totalLength) }
        catch { message = "Announce gagal: \(error.localizedDescription)" }
    }

    private func download() async {
        guard let info else { return }
        busy = true; defer { busy = false }
        let dest = store.downloadsDir.appendingPathComponent(info.name)
        do {
            try await TorrentPeerSession.downloadTorrent(info: info, destination: dest, onProgress: { p in Task { @MainActor in self.progress = p } })
            var item = DownloadItem(url: info.announce, fileName: info.name, category: .torrents, state: .completed, totalBytes: info.totalLength, downloadedBytes: info.totalLength, isTorrent: true, torrentName: info.name)
            item.completedAt = Date()
            store.items.insert(item, at: 0); store.save()
            message = "Torrent selesai: \(info.name)"
        } catch {
            if Task.isCancelled {
                message = "Dibatalkan — piece yang sudah terverifikasi tersimpan; tekan Download lagi untuk melanjutkan."
            } else {
                message = "Torrent gagal: \(error.localizedDescription)"
            }
        }
    }
}
