import SwiftUI

/// Developer & network workspace for Mac (v1.1.20, Fase 8): a category
/// sidebar (Semua / Unduhan / Developer / Privasi / Jaringan) + card grid.
/// Every card opens a feature that already exists — the same destination
/// views and sheets as ToolsHubView, only the presentation is Mac-native.
/// No placeholders: Monitor Jaringan / Pusat Aktivitas / Palet Perintah
/// do not exist yet and are not shown.
struct MacToolsView: View {
    @EnvironmentObject var store: DownloadStore
    @State private var selectedCategory: MacToolCategory? = nil
    @State private var query = ""
    @State private var sheet: MacToolSheet? = nil

    enum MacToolCategory: String, CaseIterable, Identifiable {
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

    enum MacToolDestination: Hashable {
        case apiTester, music, devTools, passwords, diagnosticLog, settings(SettingsFocus?)
    }

    enum MacToolSheet: String, Identifiable {
        case grabber, torrent, adBlock, fileSharing, terabox, youtube, mega
        var id: String { rawValue }
    }

    struct MacToolCard: Identifiable {
        var id: String { title }
        var icon: String
        var accent: Color
        var title: String
        var subtitle: String
        var pill: String?
        var destination: MacToolDestination?
        var sheet: MacToolSheet?
        var disabled: Bool = false
        var category: MacToolCategory
    }

    private var cards: [MacToolCard] {
        let storedDebrid = DebridService.allCases.filter { MJRSecrets.hasDebridKey(for: $0) }.count
        let remoteOn = store.settings.remoteControlEnabled
        let hasSession = store.browserSession != nil
        return [
            MacToolCard(icon: "music.note", accent: .mjrAccent, title: "Musik", subtitle: "Putar lagu & video yang sudah diunduh", destination: .music, category: .unduhan),
            MacToolCard(icon: "play.rectangle", accent: .mjrAccent, title: "Video Grabber", subtitle: "Temukan link media langsung di HTML", sheet: .grabber, category: .unduhan),
            MacToolCard(icon: "icloud.and.arrow.down", accent: .mjrAccent2, title: "Terabox", subtitle: "Unduh video & gambar dari link Terabox", sheet: .terabox, category: .unduhan),
            MacToolCard(icon: "play.circle.fill", accent: .red, title: "YouTube", subtitle: "Unduh video dari link YouTube", sheet: .youtube, category: .unduhan),
            MacToolCard(icon: "m.circle.fill", accent: .mjrAccent2, title: "MEGA", subtitle: "Unduh file & folder dari link MEGA", sheet: .mega, category: .unduhan),
            MacToolCard(icon: "magnet.fill", accent: .mjrWarning, title: "Add Torrent", subtitle: "Metadata torrent & peer download", pill: "Beta", sheet: .torrent, category: .unduhan),
            MacToolCard(icon: "key.fill", accent: .mjrSuccess, title: "Debrid", subtitle: "Akses premium & link debrid", pill: "\(storedDebrid)/5 Key", destination: .settings(.debrid), category: .unduhan),
            MacToolCard(icon: "wifi", accent: .mjrAccent2, title: "Remote Control", subtitle: remoteOn ? "Aktif — \(store.remoteAddress ?? "")" : "Kontrol unduhan via jaringan lokal • Atur di Pengaturan", pill: remoteOn ? "Aktif" : "Mati", destination: .settings(.remote), category: .unduhan),
            MacToolCard(icon: "bolt.horizontal.circle", accent: .mjrAccent, title: "API Tester", subtitle: "Kirim & uji permintaan HTTP", destination: .apiTester, category: .developer),
            MacToolCard(icon: "chevron.left.forwardslash.chevron.right", accent: .mjrAccent2, title: "DevTools", subtitle: hasSession ? "Konsol, elemen, jaringan & penyimpanan" : "Buka tab Browser dulu", destination: .devTools, disabled: !hasSession, category: .developer),
            MacToolCard(icon: "list.bullet.rectangle", accent: .mjrWarning, title: "Log Diagnostik", subtitle: "Baris log [TB]/[DL] dari diagnostik aplikasi", destination: .diagnosticLog, category: .developer),
            MacToolCard(icon: "shield", accent: .mjrSuccess, title: "AdBlock & Ekstensi", subtitle: "Blokir iklan & skrip pengguna", sheet: .adBlock, category: .privasi),
            MacToolCard(icon: "key", accent: .mjrAccent, title: "Kata Sandi", subtitle: "Simpan login • Face ID • Keychain", destination: .passwords, category: .privasi),
            MacToolCard(icon: "qrcode", accent: .mjrAccent, title: "Berbagi Berkas", subtitle: remoteOn ? "Kode QR + alamat untuk perangkat di WiFi yang sama" : "Belum aktif — kirim file via Wi-Fi lokal", sheet: .fileSharing, category: .jaringan),
            MacToolCard(icon: "network", accent: .mjrAccent2, title: "Proxy & DNS", subtitle: "Pengaturan proxy & DNS jaringan", destination: .settings(.network), category: .jaringan),
        ]
    }

    private var shownCards: [MacToolCard] {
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
                    .tag(nil as MacToolCategory?)
                Section("Kategori") {
                    ForEach(MacToolCategory.allCases) { cat in
                        Label(cat.title, systemImage: cat.icon)
                            .tag(cat as MacToolCategory?)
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
                        Text("Torrent dan Debrid masih eksperimental.")
                            .font(.caption)
                            .foregroundStyle(Color.mjrMuted)
                    }
                    .padding(16)
                }
                .background(Color.mjrBackground)
                .navigationTitle(selectedCategory?.title ?? "Tools")
                .navigationDestination(for: MacToolDestination.self) { dest in
                    destinationView(dest)
                }
                .sheet(item: $sheet) { s in
                    sheetView(s)
                        .mjrSheetGlass()
                        .scrollContentBackground(.hidden)
                }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.mjrMuted)
            TextField("Cari perkakas...", text: $query)
                .textFieldStyle(.plain)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.mjrMuted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.mjrSurface, in: RoundedRectangle(cornerRadius: MacDesign.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: MacDesign.cardRadius).stroke(Color.mjrBorder, lineWidth: 1))
    }

    @ViewBuilder
    private func cardView(_ card: MacToolCard) -> some View {
        let label = MacToolCardLabel(card: card)
        if let dest = card.destination {
            NavigationLink(value: dest) { label }
                .buttonStyle(.plain)
                .disabled(card.disabled)
                .opacity(card.disabled ? 0.55 : 1)
        } else if let s = card.sheet {
            Button { sheet = s } label: { label }
                .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func destinationView(_ dest: MacToolDestination) -> some View {
        switch dest {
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

    @ViewBuilder
    private func sheetView(_ s: MacToolSheet) -> some View {
        switch s {
        case .grabber: VideoGrabberView()
        case .torrent: TorrentAddView()
        case .adBlock: AdBlockPanelView()
        case .fileSharing: FileSharingView()
        case .terabox: TeraboxView()
        case .youtube: YouTubeView()
        case .mega: MegaView()
        }
    }
}

/// Compact Mac tool card: tinted icon, title + subtitle, optional pill.
private struct MacToolCardLabel: View {
    var card: MacToolsView.MacToolCard

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: card.icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(card.accent, in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(card.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let pill = card.pill {
                        Text(pill)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.mjrAccent, in: Capsule())
                    }
                }
                Text(card.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.mjrSurface, in: RoundedRectangle(cornerRadius: MacDesign.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: MacDesign.cardRadius).stroke(Color.mjrBorder, lineWidth: 1))
    }
}
