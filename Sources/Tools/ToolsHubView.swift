import SwiftUI

/// Tools hub (Paket B, Fase 4): every tool in one place, grouped by area.
/// Redesign v1.0.2: mockup-style header + search + category chips +
/// two-column cards, following the AI tab / File Saya redesigns.
///
/// Presentation rule: views that carry their own NavigationStack + Close
/// button (Video Grabber, Torrent, AdBlock & Extensions) open as sheets —
/// their native presentation. Stack-friendly views (API Tester, DevTools,
/// Passwords, Settings) open through NavigationLinks in the hub's own
/// NavigationStack. The hub itself is the Tools tab root on iPhone and the
/// detail column on iPad.
///
/// Honesty rule for status pills: a pill is shown only when it reflects
/// real state read here (Debrid key count, Remote Control on/off). Tools
/// with no readable state in this view carry no pill — no invented
/// "Aktif"/"Selesai" badges.
struct ToolsHubView: View {
    @EnvironmentObject var store: DownloadStore
    @State private var query = ""
    @State private var selectedCategory: HubCategory?
    @State private var sortAlphabetically = false
    @State private var showingGrabber = false
    @State private var showingTorrent = false
    @State private var showingAdBlock = false
    @State private var showingFileSharing = false
    @State private var showingTerabox = false
    @State private var showingYouTube = false
    @State private var showingMega = false

    fileprivate enum HubSheet { case grabber, torrent, adBlock, fileSharing, terabox, youtube, mega }
    fileprivate enum HubDestination: Hashable { case apiTester, devTools, passwords, diagnosticLog, settings(SettingsFocus?), music }

    private enum HubCategory: String, CaseIterable, Identifiable {
        case unduhan, developer, privasi, jaringan
        var id: String { rawValue }
        var title: String {
            switch self {
            case .unduhan: return "Unduhan"
            case .developer: return "Developer"
            case .privasi: return "Privasi"
            case .jaringan: return "Jaringan"
            }
        }
        var icon: String {
            switch self {
            case .unduhan: return "square.and.arrow.down"
            case .developer: return "laptopcomputer"
            case .privasi: return "shield.fill"
            case .jaringan: return "globe"
            }
        }
    }

    fileprivate struct HubCard: Identifiable {
        var id: String { title }
        let icon: String
        let iconText: String?
        let accent: Color
        let title: String
        let subtitle: String
        let pill: String?
        let pillTint: Color
        let fullWidth: Bool
        let destination: HubDestination?
        let sheet: HubSheet?
        let disabled: Bool
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Semua perkakas dalam satu tempat • \(allCards.count) Alat")
                    .font(.subheadline)
                    .foregroundStyle(Color.mjrMuted)
                searchCapsule
                categoryChips
                if sections.isEmpty {
                    MJREmptyState(icon: "magnifyingglass", title: "Tidak ditemukan", message: "Tidak ada perkakas yang cocok dengan pencarian.")
                        .padding(.top, 24)
                } else {
                    ForEach(sections, id: \.category) { section in
                        hubSection(title: section.category.title, cards: section.cards)
                    }
                }
                Text("Torrent dan Debrid masih eksperimental. Monitor Jaringan, Pusat Aktivitas, dan Palet Perintah hadir di Fase 7.")
                    .font(.caption)
                    .foregroundStyle(Color.mjrMuted)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 36)
        }
        .background(Color.mjrBackground)
        .navigationTitle("Perkakas")
        .navigationBarTitleDisplayMode(.large)
        .navigationDestination(for: HubDestination.self) { destination in
            switch destination {
            case .apiTester:
                ApiTesterView()
            case .music:
                MusicLibraryView()
            case .devTools:
                if let session = store.browserSession {
                    DevToolsView(session: session)
                } else {
                    MJREmptyState(icon: "chevron.left.forwardslash.chevron.right", title: "DevTools", message: "Open the Browser tab first, then come back here.")
                }
            case .passwords:
                PasswordsView()
            case .diagnosticLog:
                DiagnosticLogView()
            case .settings(let focus):
                SettingsView(showsDoneButton: false, focus: focus)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: HubDestination.settings(nil)) {
                    Image(systemName: "gearshape")
                }
            }
        }
        .sheet(isPresented: $showingGrabber) { VideoGrabberView().mjrSheetGlass().scrollContentBackground(.hidden) }
        .sheet(isPresented: $showingTorrent) { TorrentAddView().mjrSheetGlass().scrollContentBackground(.hidden) }
        .sheet(isPresented: $showingAdBlock) { AdBlockPanelView().mjrSheetGlass().scrollContentBackground(.hidden) }
        .sheet(isPresented: $showingFileSharing) { FileSharingView().mjrSheetGlass().scrollContentBackground(.hidden) }
        .sheet(isPresented: $showingTerabox) { TeraboxView().mjrSheetGlass().scrollContentBackground(.hidden) }
        .sheet(isPresented: $showingYouTube) { YouTubeView().mjrSheetGlass().scrollContentBackground(.hidden) }
        .sheet(isPresented: $showingMega) { MegaView().mjrSheetGlass().scrollContentBackground(.hidden) }
    }

    // MARK: - Search + categories

    private var searchCapsule: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.mjrMuted)
            TextField("Cari perkakas...", text: $query)
                .font(.body)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.mjrMuted)
                }
                .buttonStyle(.plain)
            }
            Menu {
                Button {
                    sortAlphabetically = false
                    MJRHaptics.tap()
                } label: {
                    HStack {
                        Text("Urutan bawaan")
                        if !sortAlphabetically { Image(systemName: "checkmark") }
                    }
                }
                Button {
                    sortAlphabetically = true
                    MJRHaptics.tap()
                } label: {
                    HStack {
                        Text("Nama A–Z")
                        if sortAlphabetically { Image(systemName: "checkmark") }
                    }
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .foregroundStyle(Color.mjrAccent)
                    .font(.system(size: 15, weight: .semibold))
                    .padding(4)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.mjrSurface, in: Capsule())
        .overlay(Capsule().stroke(Color.mjrBorder, lineWidth: 1))
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                categoryChip(title: "Semua", icon: nil, selected: selectedCategory == nil) {
                    selectedCategory = nil
                }
                ForEach(HubCategory.allCases) { category in
                    categoryChip(title: category.title, icon: category.icon, selected: selectedCategory == category) {
                        selectedCategory = category
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func categoryChip(title: String, icon: String?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            MJRHaptics.tap()
            action()
        } label: {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .semibold))
                }
                Text(title)
                    .font(.subheadline)
                    .fontWeight(selected ? .semibold : .regular)
            }
            .foregroundStyle(selected ? .white : Color.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(selected ? Color.mjrAccent : Color.mjrSurface, in: Capsule())
            .overlay(Capsule().stroke(Color.mjrBorder, lineWidth: selected ? 0 : 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Cards

    private struct HubSection: Identifiable {
        var id: String { category.rawValue }
        let category: HubCategory
        let cards: [HubCard]
    }

    private var sections: [HubSection] {
        let all: [(HubCategory, [HubCard])] = [
            (.unduhan, unduhanCards),
            (.developer, developerCards),
            (.privasi, privacyCards),
            (.jaringan, networkCards),
        ]
        return all.compactMap { category, cards in
            guard selectedCategory == nil || selectedCategory == category else { return nil }
            let shown = visible(cards)
            guard !shown.isEmpty else { return nil }
            return HubSection(category: category, cards: shown)
        }
    }

    private var allCards: [HubCard] {
        unduhanCards + developerCards + privacyCards + networkCards
    }

    private var unduhanCards: [HubCard] {
        let storedDebrid = DebridService.allCases.filter { MJRSecrets.hasDebridKey(for: $0) }.count
        let remoteOn = store.settings.remoteControlEnabled
        return [
            HubCard(icon: "music.note", iconText: nil, accent: .mjrAccent, title: "Musik", subtitle: "Putar lagu & video yang sudah diunduh", pill: nil, pillTint: .mjrAccent, fullWidth: false, destination: .music, sheet: nil, disabled: false),
            HubCard(icon: "play.rectangle", iconText: nil, accent: .mjrAccent, title: "Video Grabber", subtitle: "Temukan link media langsung di HTML", pill: nil, pillTint: .mjrAccent, fullWidth: false, destination: nil, sheet: .grabber, disabled: false),
            HubCard(icon: "icloud.and.arrow.down", iconText: nil, accent: .mjrAccent2, title: "Terabox", subtitle: "Unduh video & gambar dari link Terabox", pill: nil, pillTint: .mjrAccent, fullWidth: false, destination: nil, sheet: .terabox, disabled: false),
            HubCard(icon: "play.circle.fill", iconText: nil, accent: .red, title: "YouTube", subtitle: "Unduh video dari link YouTube", pill: nil, pillTint: .mjrAccent, fullWidth: false, destination: nil, sheet: .youtube, disabled: false),
            HubCard(icon: "m.circle.fill", iconText: nil, accent: .mjrAccent2, title: "MEGA", subtitle: "Unduh file & folder dari link MEGA", pill: nil, pillTint: .mjrAccent, fullWidth: false, destination: nil, sheet: .mega, disabled: false),
            HubCard(icon: "magnet.fill", iconText: nil, accent: .mjrWarning, title: "Add Torrent", subtitle: "Metadata torrent & peer download", pill: "Beta", pillTint: .mjrWarning, fullWidth: false, destination: nil, sheet: .torrent, disabled: false),
            HubCard(icon: "key.fill", iconText: nil, accent: .mjrSuccess, title: "Debrid", subtitle: "Akses premium & link debrid", pill: "\(storedDebrid)/5 Key", pillTint: .mjrSuccess, fullWidth: false, destination: .settings(.debrid), sheet: nil, disabled: false),
            HubCard(icon: "wifi", iconText: nil, accent: .mjrAccent2, title: "Remote Control", subtitle: remoteOn ? "Aktif — \(store.remoteAddress ?? "")" : "Kontrol unduhan via jaringan lokal • Atur di Pengaturan", pill: remoteOn ? "Aktif" : "Mati", pillTint: remoteOn ? .mjrSuccess : .mjrMuted, fullWidth: true, destination: .settings(.remote), sheet: nil, disabled: false),
        ]
    }

    private var developerCards: [HubCard] {
        let hasSession = store.browserSession != nil
        return [
            HubCard(icon: "bolt.horizontal.circle", iconText: "HTTP", accent: .mjrAccent, title: "API Tester", subtitle: "Kirim & uji permintaan HTTP", pill: nil, pillTint: .mjrAccent, fullWidth: false, destination: .apiTester, sheet: nil, disabled: false),
            HubCard(icon: "chevron.left.forwardslash.chevron.right", iconText: nil, accent: .mjrAccent2, title: "DevTools", subtitle: hasSession ? "Konsol, elemen, jaringan & penyimpanan" : "Buka tab Browser dulu", pill: nil, pillTint: .mjrAccent, fullWidth: false, destination: .devTools, sheet: nil, disabled: !hasSession),
            HubCard(icon: "list.bullet.rectangle", iconText: nil, accent: .mjrWarning, title: "Log Diagnostik", subtitle: "Baris log [TB]/[DL] dari diagnostik aplikasi", pill: nil, pillTint: .mjrAccent, fullWidth: true, destination: .diagnosticLog, sheet: nil, disabled: false),
        ]
    }

    private var privacyCards: [HubCard] {
        [
            HubCard(icon: "shield", iconText: nil, accent: .mjrSuccess, title: "AdBlock & Ekstensi", subtitle: "Blokir iklan & skrip pengguna", pill: nil, pillTint: .mjrAccent, fullWidth: false, destination: nil, sheet: .adBlock, disabled: false),
            HubCard(icon: "key", iconText: nil, accent: .mjrAccent, title: "Kata Sandi", subtitle: "Simpan login • Face ID • Keychain", pill: nil, pillTint: .mjrAccent, fullWidth: false, destination: .passwords, sheet: nil, disabled: false),
        ]
    }

    private var networkCards: [HubCard] {
        let remoteOn = store.settings.remoteControlEnabled
        return [
            // Tanpa pil: judul + pil tidak muat sebaris di kartu
            // setengah lebar; keadaan dibawa subjudul ("Belum aktif").
            HubCard(icon: "qrcode", iconText: nil, accent: .mjrAccent, title: "Berbagi Berkas", subtitle: remoteOn ? "Kode QR + alamat untuk perangkat di WiFi yang sama" : "Belum aktif — kirim file via Wi-Fi lokal", pill: nil, pillTint: .mjrAccent, fullWidth: false, destination: nil, sheet: .fileSharing, disabled: false),
            HubCard(icon: "network", iconText: nil, accent: .mjrAccent2, title: "Proxy & DNS", subtitle: "Pengaturan proxy & DNS jaringan", pill: nil, pillTint: .mjrAccent, fullWidth: false, destination: .settings(.network), sheet: nil, disabled: false),
        ]
    }

    private func visible(_ cards: [HubCard]) -> [HubCard] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var shown = cards
        if !q.isEmpty {
            shown = shown.filter {
                $0.title.localizedCaseInsensitiveContains(q) || $0.subtitle.localizedCaseInsensitiveContains(q)
            }
        }
        if sortAlphabetically {
            shown = shown.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        return shown
    }

    @ViewBuilder
    private func hubSection(title: String, cards: [HubCard]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title3)
                .fontWeight(.semibold)
            // Grid 2 kolom untuk kartu biasa; kartu fullWidth
            // (Remote Control, Log Diagnostik — keduanya terakhir di
            // bagiannya) dirender sebagai baris sendiri. gridCellColumns
            // tidak jalan di perangkat (.102: Remote tampil setengah
            // lebar), jadi spanning grid tidak dipakai lagi.
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                ForEach(cards.filter { !$0.fullWidth }) { card in
                    cardView(card)
                }
            }
            ForEach(cards.filter(\.fullWidth)) { card in
                cardView(card)
            }
        }
    }

    @ViewBuilder
    private func cardView(_ card: HubCard) -> some View {
        let label = HubCardLabel(card: card)
        if let destination = card.destination {
            NavigationLink(value: destination) { label }
                .buttonStyle(.plain)
                .disabled(card.disabled)
                .opacity(card.disabled ? 0.55 : 1)
        } else if let sheet = card.sheet {
            Button { openSheet(sheet) } label: { label }
                .buttonStyle(.plain)
        }
    }

    private func openSheet(_ sheet: HubSheet) {
        MJRHaptics.tap()
        switch sheet {
        case .grabber: showingGrabber = true
        case .torrent: showingTorrent = true
        case .adBlock: showingAdBlock = true
        case .fileSharing: showingFileSharing = true
        case .terabox: showingTerabox = true
        case .youtube: showingYouTube = true
        case .mega: showingMega = true
        }
    }
}

/// The card visuals shared by the hub's link and sheet cards. Kept
/// separate from MJRToolCard (which is a Button) so the same label can
/// sit inside a NavigationLink without a nested button.
private struct HubCardLabel: View {
    var card: ToolsHubView.HubCard

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(card.accent.opacity(0.14))
                    .frame(width: 40, height: 40)
                if let iconText = card.iconText {
                    Text(iconText)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(card.accent)
                } else if card.icon == "magnet.fill" {
                    // SF "magnet"/"magnet.fill" render empty on device
                    // (verified 2026-12-01), so the magnet is drawn.
                    MagnetMark(color: card.accent)
                } else {
                    Image(systemName: card.icon)
                        .foregroundStyle(card.accent)
                        .font(.system(size: 18, weight: .semibold))
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(card.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    if let pill = card.pill {
                        Text(pill)
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .foregroundStyle(card.pillTint)
                            // Pil tidak boleh melipat: di .102 pil
                            // "0 dari 5 Key" melipat jadi 4 baris dan
                            // membuat kartunya jauh lebih tinggi.
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(card.pillTint.opacity(0.14), in: Capsule())
                    }
                }
                Text(card.subtitle)
                    .font(.caption)
                    .foregroundStyle(Color.mjrMuted)
                    .lineLimit(2)
            }
            .padding(.top, 1)
        }
        // Isi tinggi baris grid: semua kartu sebaris sama tinggi,
        // tidak lagi zig-zag (tengah-bawah) seperti di .102.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(12)
        .background(Color.mjrSurface, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.mjrBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.05), radius: 10, y: 2)
    }
}
