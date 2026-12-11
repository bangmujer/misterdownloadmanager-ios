import Combine
import Foundation
import SwiftUI
import UserNotifications
import UIKit

final class ProgressCounter {
    private let lock = NSLock()
    private(set) var total: Int64 = 0
    func add(_ n: Int64) { lock.lock(); total += n; lock.unlock() }
    func reset(to value: Int64) { lock.lock(); total = value; lock.unlock() }
}

@MainActor
final class DownloadStore: ObservableObject {
    @Published var items: [DownloadItem] = [] {
        // Setiap perubahan status unduhan (progres, jeda, selesai,
        // hapus) menyelaraskan Live Activity; throttling-nya di
        // dalam center, jadi panggilan ini murah. Di Mac (Catalyst)
        // ActivityKit tidak ada — panggilan dimatikan (v1.1.9).
        didSet {
            #if !targetEnvironment(macCatalyst)
            syncLiveActivity()
            #endif
        }
    }
    @Published var settings = AppSettings()
    @Published var selectedCategory: DownloadCategory = .all
    @Published var searchText = ""
    @Published var pendingClipboardURL: String?
    /// Latest valid link seen on the pasteboard (drives the "+" menu's
    /// "Add from Clipboard" row). Reading the pasteboard from a view
    /// body would re-trigger the iOS "Pasted from …" banner on every
    /// redraw, so views read this state instead of UIPasteboard.
    @Published var lastClipboardURL: String?
    /// Pasteboard changeCount last acted on. changeCount is metadata:
    /// reading it never triggers the iOS paste banner, so the 3-second
    /// timer only touches the real pasteboard content when something
    /// was actually copied since the last check.
    private var lastClipboardChangeCount: Int?
    /// Links already offered once this launch. The in-app clipboard
    /// banner appears only the first time each link is seen.
    private var offeredClipboardURLs: Set<String> = []
    @Published var remoteAddress: String?
    @Published var lastError: String?
    @Published var browserSettings = BrowserSettings()
    /// Set when a script file is opened from another app (Files share
    /// sheet / Open in), so the UI can confirm the import.
    @Published var lastImportMessage: String?
    @Published var aiHandoff: AIChatHandoff?
    /// URL yang diminta dibuka di browser Mac (v1.1.20 Fase 3): sidebar
    /// aplikasi (Terbaru/Favorit) mengisinya lalu pindah ke tab Browser;
    /// BrowserView mengonsumsinya sekali saat muncul. iOS tidak pernah mengisinya.
    @Published var pendingBrowserURL: String? = nil

    /// The live browser session, set by BrowserView on appear. Lets
    /// the AI agent tools list tabs and read the current page. Weak:
    /// the browser view owns the session.
    weak var browserSession: BrowserSession?
    /// Sinyal scroll tab Browser untuk opsi sembunyikan tab bar
    /// (v1.2.42): BrowserView menulis session.chromeCollapsed ke sini
    /// lewat onChange; ContentView membacanya untuk menyembunyikan /
    /// memunculkan tab bar. Bukan per tab web — sama globalnya dengan
    /// pil chrome yang menciut.
    @Published var tabBarHiddenByScroll = false
    weak var apiTester: ApiTesterStore?
    @Published var browserHistory: [BrowserHistoryEntry] = []
    /// Measured tracker/ad-block stats (see BlockStats.swift).
    let blockStats = BlockStatsStore()
    /// Saved website logins (passwords live in the Keychain, metadata in
    /// a JSON file). Changes forward to this store's objectWillChange so
    /// views observing the DownloadStore refresh when logins change.
    let passwords = PasswordStore()
    private var cancellables: Set<AnyCancellable> = []
    @Published var readingList: [ReadingListItem] = []

    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var schedulerTimer: Timer?
    private var clipboardTimer: Timer?

    nonisolated static func downloadsDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    nonisolated static func segmentsDirectory() -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("mjr-segments", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    var downloadsDir: URL { DownloadStore.downloadsDirectory() }
    var segmentsDir: URL { DownloadStore.segmentsDirectory() }
    private var stateURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("mjr-state.json")
    }
    private var browserSettingsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("mjr-browser-settings.json")
    }
    func saveBrowserSettings() {
        settingsSaveTask?.cancel()
        let snapshot = browserSettings
        settingsSaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: browserSettingsURL, options: .atomic)
            }
        }
    }
    private func loadBrowserSettings() {
        guard let data = try? Data(contentsOf: browserSettingsURL) else { return }
        guard var decoded = try? JSONDecoder().decode(BrowserSettings.self, from: data) else {
            quarantineCorruptFile(at: browserSettingsURL, label: "pengaturan browser")
            return
        }
        // One-time migration: the old "Desktop site" switch becomes the
        // Safari Mac template; afterwards the preset is the only source.
        if decoded.desktopMode && decoded.userAgentPreset == UserAgentPreset.default.rawValue {
            decoded.userAgentPreset = UserAgentPreset.mac.rawValue
            decoded.desktopMode = false
        }
        // One-time builtin seeding: saved settings from before a
        // builtin existed gain it (Gallery Unlock, added v0.6.129);
        // the version marker keeps a deleted builtin deleted.
        var seeded = false
        if decoded.builtinSeedVersion < 1 {
            for builtin in BrowserExtension.builtins where !decoded.extensions.contains(where: { $0.name == builtin.name }) {
                var toAppend = builtin
                if toAppend.name == "Gallery Unlock (Pick File)" {
                    toAppend.source = BrowserExtension.galleryUnlockSource(compress: decoded.galleryUnlockCompress, galleryOn: decoded.galleryUnlockAllSites)
                }
                decoded.extensions.append(toAppend)
            }
            decoded.builtinSeedVersion = 1
            seeded = true
        }
        // Saved-copy upgrade (v0.6.138): the saved copy of Gallery
        // Unlock still carries an older bundled source — the bundled
        // source alone would never reach existing installs. Replace
        // the saved source (and its match/start flags) with the
        // current bundle, keeping the user's own on/off toggle.
        if decoded.builtinSeedVersion < 2,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Gallery Unlock (Pick File)" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }) {
                decoded.extensions[idx].source = builtin.source
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            // Absent on purpose (user deleted it): do not re-add.
            decoded.builtinSeedVersion = 2
            seeded = true
        }
        // v5 restore (v0.6.140): the user re-sent pickfile.js (v5) as
        // the reference script — the bundled v6 was never his script
        // and its failure was injection, not logic. Restore the saved
        // copy to the v5 bundle, keeping the on/off toggle.
        if decoded.builtinSeedVersion < 3,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Gallery Unlock (Pick File)" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }) {
                decoded.extensions[idx].source = builtin.source
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 3
            seeded = true
        }
        // Repeat-pick fix (v0.6.147): the bundled v5 script's 'files'
        // handoff lacked configurable: true, so the second pick on
        // the same input threw and the page kept the first photo.
        // Push the fixed bundle to the saved copy, keeping the toggle.
        if decoded.builtinSeedVersion < 4,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Gallery Unlock (Pick File)" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }) {
                decoded.extensions[idx].source = builtin.source
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 4
            seeded = true
        }
        // Live-input fix (v0.6.148): camera captures take long enough
        // for the page to re-render and replace the file input, so
        // the handoff must re-resolve the live node at change time.
        // Push the fixed bundle to the saved copy, keeping the toggle.
        if decoded.builtinSeedVersion < 5,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Gallery Unlock (Pick File)" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }) {
                decoded.extensions[idx].source = BrowserExtension.galleryUnlockSource(compress: decoded.galleryUnlockCompress, galleryOn: decoded.galleryUnlockAllSites)
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 5
            seeded = true
        }
        // Compression flag (v0.6.149): the bundle is built with the
        // compress switch baked in. Push the bundle matching the
        // saved switch, keeping the on/off toggle.
        if decoded.builtinSeedVersion < 6,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Gallery Unlock (Pick File)" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }) {
                decoded.extensions[idx].source = BrowserExtension.galleryUnlockSource(compress: decoded.galleryUnlockCompress, galleryOn: decoded.galleryUnlockAllSites)
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 6
            seeded = true
        }
        // Seed-ladder numbering (audit v1.2.46 m1): versions 7–9 have
        // no blocks — v7/v8 were never assigned, v9's Gallery Unlock
        // refresh was subsumed into the v10 block below, which jumps
        // the marker straight from 6 to 10. The gap is intentional;
        // do not "fill" it with no-op blocks.
        // Inspection auto-on for gallery too (v0.6.153): the gallery
        // switch now defaults off and only extends the hijack to
        // other sites — the LAN page always gets it. The saved
        // copy's `enabled` is forced back on, because the old
        // toggle semantics stored off there. This does NOT override
        // a user choice: the builtin default is enabled:true and the
        // real user-facing switches live INSIDE the script
        // (galleryUnlockCompress/galleryUnlockAllSites flags baked
        // into the source); `enabled` only controls whether the
        // script is installed at all. Push the bundle to the
        // saved copy, keeping the toggles. (Subsumes the v9 block.)
        if decoded.builtinSeedVersion < 10,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Gallery Unlock (Pick File)" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }) {
                decoded.extensions[idx].source = BrowserExtension.galleryUnlockSource(compress: decoded.galleryUnlockCompress, galleryOn: decoded.galleryUnlockAllSites)
                decoded.extensions[idx].enabled = true
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 10
            seeded = true
        }
        // Lock builtins (v0.6.156): built-in extensions are on/off
        // only in the Extensions sheet. Mark the pristine saved
        // copies — old JSON has no flag. Gallery Unlock is matched
        // by name alone (its saved source is flag-baked); the other
        // two must still carry the pristine bundled source, so an
        // already-edited copy stays an editable user extension.
        if decoded.builtinSeedVersion < 11 {
            for builtin in BrowserExtension.builtins {
                if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }),
                   builtin.name == "Gallery Unlock (Pick File)" || decoded.extensions[idx].source == builtin.source {
                    decoded.extensions[idx].builtin = true
                }
            }
            decoded.builtinSeedVersion = 11
            seeded = true
        }
        // Feed ad hider (v1.0.10): new builtin — append to saved
        // settings that predate it. A copy deleted by the user stays
        // deleted: this block only runs once per install.
        if decoded.builtinSeedVersion < 12,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Sembunyikan Iklan Feed" }) {
            if !decoded.extensions.contains(where: { $0.name == builtin.name }) {
                decoded.extensions.append(builtin)
            }
            decoded.builtinSeedVersion = 12
            seeded = true
        }
        // Overlay-remover login guard (v1.0.25): the old one-shot
        // source hid ANY fixed element taller than half the
        // viewport — including the login card on the inspection LAN
        // page, so the Sign In button vanished. Push the guarded
        // bundle (never hide an element containing a password
        // field) to the saved copy, keeping the user's own on/off
        // toggle. Only pristine builtin copies are refreshed; an
        // edited copy stays the user's.
        if decoded.builtinSeedVersion < 13,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Remove full-screen overlays" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }),
               decoded.extensions[idx].builtin {
                decoded.extensions[idx].source = builtin.source
            }
            decoded.builtinSeedVersion = 13
            seeded = true
        }
        // Auto Normal Inspeksi (v1.2.1): new builtin - append to saved
        // settings that predate it. A copy deleted by the user stays
        // deleted: this block only runs once per install.
        if decoded.builtinSeedVersion < 14,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Auto Normal Inspeksi" }) {
            if !decoded.extensions.contains(where: { $0.name == builtin.name }) {
                decoded.extensions.append(builtin)
            }
            decoded.builtinSeedVersion = 14
            seeded = true
        }
        // Auto Normal v6 refresh (v1.2.6): the v1.2.3 bundle upgraded
        // the builtin from v5 to v6 (capacitor 0-8 chooser), but saved
        // settings keep the old v5 source - the v14 seed only appends
        // a missing copy and never refreshes it, so upgraded installs
        // kept running v5. Push the current bundle to the pristine
        // saved copy, keeping the user's on/off toggle. Only pristine
        // builtin copies are refreshed; a deleted or edited copy
        // stays untouched.
        if decoded.builtinSeedVersion < 15,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Auto Normal Inspeksi" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }),
               decoded.extensions[idx].builtin {
                decoded.extensions[idx].source = builtin.source
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 15
            seeded = true
        }
        // Auto Normal v7 refresh (v1.2.20): the bundle adds auto-fill
        // 27 for the PLC cable terminal item ("PLC接线端子 Terminal
        // kabel PLC", reading column), but saved settings keep the
        // old v6 source - the v15 seed already refreshed once, so a
        // new ladder step is needed or upgraded installs keep running
        // v6. Push the current bundle to the pristine saved copy,
        // keeping the user's on/off toggle. Only pristine builtin
        // copies are refreshed; a deleted or edited copy stays
        // untouched.
        if decoded.builtinSeedVersion < 16,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Auto Normal Inspeksi" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }),
               decoded.extensions[idx].builtin {
                decoded.extensions[idx].source = builtin.source
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 16
            seeded = true
        }
        // Auto Normal v8 refresh (v1.2.67): the bundle adds the
        // three-phase current unbalance panel ((Max - Min) / Total with
        // the decimal result, current items only), but saved settings
        // keep the old v7 source - the v16 seed already refreshed once,
        // so a new ladder step is needed or upgraded installs keep
        // running v7. Push the current bundle to the pristine saved
        // copy, keeping the user's on/off toggle. Only pristine builtin
        // copies are refreshed; a deleted or edited copy stays
        // untouched.
        if decoded.builtinSeedVersion < 17,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Auto Normal Inspeksi" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }),
               decoded.extensions[idx].builtin {
                decoded.extensions[idx].source = builtin.source
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 17
            seeded = true
        }
        // Auto Normal v8 header rebrand (v1.2.68): @namespace becomes
        // https://mjr-dev.my.id and @author mjr-dev is added; no behavior
        // change. The v17 seed already refreshed once, so a new ladder
        // step is needed or upgraded installs keep the old header.
        // Push the current bundle to the pristine saved copy, keeping
        // the user's on/off toggle. Only pristine builtin copies are
        // refreshed; a deleted or edited copy stays untouched.
        if decoded.builtinSeedVersion < 18,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Auto Normal Inspeksi" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }),
               decoded.extensions[idx].builtin {
                decoded.extensions[idx].source = builtin.source
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 18
            seeded = true
        }
        // Auto Normal v9 (v1.2.69): tombol "Baca meter" di item arus /
        // tegangan tiga fasa (OCR display + cek AVG + konfirmasi).
        // Push the current bundle to the pristine saved copy, keeping
        // the user's on/off toggle. Only pristine builtin copies are
        // refreshed; a deleted or edited copy stays untouched.
        if decoded.builtinSeedVersion < 19,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Auto Normal Inspeksi" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }),
               decoded.extensions[idx].builtin {
                decoded.extensions[idx].source = builtin.source
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 19
            seeded = true
        }
        // Auto Normal v10 (v1.2.71): "Baca meter" membaca foto Site
        // Photo yang sudah diunggah di kartu (tanpa memotret ulang),
        // rujukan kartu langsung anti salah kartu, dan pengisian
        // hardened (native setter + verifikasi baca-balik).
        // Push the current bundle to the pristine saved copy, keeping
        // the user's on/off toggle. Only pristine builtin copies are
        // refreshed; a deleted or edited copy stays untouched.
        if decoded.builtinSeedVersion < 20,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Auto Normal Inspeksi" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }),
               decoded.extensions[idx].builtin {
                decoded.extensions[idx].source = builtin.source
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 20
            seeded = true
        }
        // Auto Normal v11 (v1.2.75): "Baca meter" memakai file asli
        // yang disimpan Gallery Unlock di __mjrOriginalFiles sebelum
        // kompresi upload, tanpa canvas 1600px, supaya OCR membaca
        // piksel asli. Upload ke server tetap terkompresi seperti biasa.
        // Push the current bundle to the pristine saved copy, keeping
        // the user's on/off toggle. Only pristine builtin copies are
        // refreshed; a deleted or edited copy stays untouched.
        if decoded.builtinSeedVersion < 21,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Auto Normal Inspeksi" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }),
               decoded.extensions[idx].builtin {
                decoded.extensions[idx].source = builtin.source
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 21
            seeded = true
        }
        // Auto Normal v12 (v1.2.76): simpanan file asli dilepas otomatis
        // begitu alur baca meter selesai (isi ke form / batal), supaya
        // tidak menahan memori halaman. Perilaku baca v11 tidak berubah.
        // Push the current bundle to the pristine saved copy, keeping
        // the user's on/off toggle. Only pristine builtin copies are
        // refreshed; a deleted or edited copy stays untouched.
        if decoded.builtinSeedVersion < 22,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Auto Normal Inspeksi" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }),
               decoded.extensions[idx].builtin {
                decoded.extensions[idx].source = builtin.source
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 22
            seeded = true
        }
        // Auto Normal v13 (v1.2.79): "Baca meter" memakai simpanan
        // file asli dari input sedokumen (#cameraInput di luar kartu)
        // kalau kartu punya pratinjau Site Photo, dan pembersihan
        // simpanan menjangkau input di luar kartu. Perilaku lain
        // v12 tidak berubah.
        // Push the current bundle to the pristine saved copy, keeping
        // the user's on/off toggle. Only pristine builtin copies are
        // refreshed; a deleted or edited copy stays untouched.
        if decoded.builtinSeedVersion < 23,
           let builtin = BrowserExtension.builtins.first(where: { $0.name == "Auto Normal Inspeksi" }) {
            if let idx = decoded.extensions.firstIndex(where: { $0.name == builtin.name }),
               decoded.extensions[idx].builtin {
                decoded.extensions[idx].source = builtin.source
                decoded.extensions[idx].atDocumentStart = builtin.atDocumentStart
                decoded.extensions[idx].matches = builtin.matches
                decoded.extensions[idx].excludes = builtin.excludes
            }
            decoded.builtinSeedVersion = 23
            seeded = true
        }
        // Start-page split (v1.0.55): the single "Saran" section becomes
        // three — Terakhir Dikunjungi, Sering Dikunjungi, Rekomendasi —
        // keeping its position and visibility.
        if let saranIdx = decoded.startPageSections.firstIndex(where: { $0.id == "saran" }) {
            let visible = decoded.startPageSections[saranIdx].visible
            let hasNew = decoded.startPageSections.contains(where: { ["recent", "frequent", "recommended"].contains($0.id) })
            if !hasNew {
                decoded.startPageSections.replaceSubrange(saranIdx...saranIdx, with: [
                    StartPageSectionConfig(id: "recent", visible: visible),
                    StartPageSectionConfig(id: "frequent", visible: visible),
                    StartPageSectionConfig(id: "recommended", visible: visible),
                ])
            } else {
                decoded.startPageSections.remove(at: saranIdx)
            }
            seeded = true
        }
        // Timer bypass default-on (v1.0.65): "Lewati timer" now
        // defaults to on, and existing installs get it turned on
        // once — saved JSON from before already carries
        // skipTimers=false, which a default change alone cannot
        // override. The switch stays fully user-controllable
        // afterwards; this block never runs again.
        if !decoded.skipTimersDefaultApplied {
            decoded.skipTimers = true
            decoded.skipTimersDefaultApplied = true
            seeded = true
        }
        browserSettings = decoded
        if seeded { saveBrowserSettings() }
    }

    /// Gallery Unlock compression switch: stores the flag and rewrites
    /// the saved Gallery Unlock bundle with the flags baked in, so both
    /// injection paths (user script + document-start evaluation) see
    /// the same source. Takes effect on the next page load.
    func setGalleryUnlockCompress(_ on: Bool) {
        browserSettings.galleryUnlockCompress = on
        if let idx = browserSettings.extensions.firstIndex(where: { $0.name == "Gallery Unlock (Pick File)" }) {
            browserSettings.extensions[idx].source = BrowserExtension.galleryUnlockSource(compress: on, galleryOn: browserSettings.galleryUnlockAllSites)
        }
        saveBrowserSettings()
    }

    /// Gallery Unlock all-sites switch: same bundle rewrite as above.
    /// The inspection LAN page is unaffected — it always gets the
    /// hijack automatically.
    func setGalleryUnlockAllSites(_ on: Bool) {
        browserSettings.galleryUnlockAllSites = on
        if let idx = browserSettings.extensions.firstIndex(where: { $0.name == "Gallery Unlock (Pick File)" }) {
            browserSettings.extensions[idx].source = BrowserExtension.galleryUnlockSource(compress: browserSettings.galleryUnlockCompress, galleryOn: on)
        }
        saveBrowserSettings()
    }

    /// Adds pasted/imported JS source as an extension, honouring the
    /// userscript metadata block (@name, @run-at, @match/@include,
    /// @exclude). Returns the message to show the user.
    @discardableResult
    func importUserscript(source: String, fileName: String) -> String {
        let meta = BrowserExtension.userscriptMeta(source)
        var base = (fileName as NSString).deletingPathExtension
        if base.hasSuffix(".user") { base = String(base.dropLast(5)) }
        let name = meta.name ?? (base.isEmpty ? "Userscript" : base)
        browserSettings.extensions.append(BrowserExtension(name: name, source: source, enabled: true, atDocumentStart: meta.atStart, matches: meta.matches, excludes: meta.excludes))
        saveBrowserSettings()
        var message = "\"\(name)\" diimpor\(meta.atStart ? " (awal dokumen)" : "")"
        if !meta.matches.isEmpty { message += " — hanya: \(meta.matches.joined(separator: ", "))" }
        return message
    }

    /// Imports a script file handed to the app (Files share sheet /
    /// Open in). Copies it into Downloads too, so it also shows up in
    /// My Files. Returns the message to show, or nil when the file is
    /// not a script.
    func importOpenedScriptFile(_ url: URL) -> String? {
        guard ["js", "mjs", "txt"].contains(url.pathExtension.lowercased()) else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let source = BrowserExtension.decodeScript(data),
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "File kosong atau bukan teks."
        }
        let dest = downloadsDir.appendingPathComponent(url.lastPathComponent)
        if dest != url { try? FileManager.default.copyItem(at: url, to: dest) }
        return importUserscript(source: source, fileName: url.lastPathComponent)
    }

    // MARK: - Browser history

    private var browserHistoryURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("mjr-browser-history.json")
    }
    func saveBrowserHistory() {
        let capped = Array(browserHistory.suffix(500))
        if let data = try? JSONEncoder().encode(capped) {
            try? data.write(to: browserHistoryURL, options: .atomic)
        }
    }
    private func loadBrowserHistory() {
        guard let data = try? Data(contentsOf: browserHistoryURL) else { return }
        guard let (good, bad) = Self.decodeLossyArray(BrowserHistoryEntry.self, from: data) else {
            quarantineCorruptFile(at: browserHistoryURL, label: "riwayat browser")
            return
        }
        if bad > 0 { MJRLog("[STATE] \(bad) entri riwayat rusak dilewati") }
        browserHistory = good
    }
    func recordHistory(title: String, urlString: String) {
        if let last = browserHistory.last, last.urlString == urlString { return }
        browserHistory.append(BrowserHistoryEntry(title: title, urlString: urlString))
        if browserHistory.count > 500 { browserHistory.removeFirst(browserHistory.count - 500) }
        saveBrowserHistory()
    }
    func removeHistoryEntry(id: UUID) {
        browserHistory.removeAll { $0.id == id }
        saveBrowserHistory()
    }
    func clearBrowserHistory() {
        browserHistory = []
        saveBrowserHistory()
    }

    // MARK: - Reading list

    private var readingListURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("mjr-reading-list.json")
    }
    func saveReadingList() {
        if let data = try? JSONEncoder().encode(readingList) {
            try? data.write(to: readingListURL, options: .atomic)
        }
    }
    private func loadReadingList() {
        guard let data = try? Data(contentsOf: readingListURL) else { return }
        guard let (good, bad) = Self.decodeLossyArray(ReadingListItem.self, from: data) else {
            quarantineCorruptFile(at: readingListURL, label: "daftar bacaan")
            return
        }
        if bad > 0 { MJRLog("[STATE] \(bad) item daftar bacaan rusak dilewati") }
        readingList = good
    }
    /// Returns false when the URL is already saved.
    @discardableResult
    func addReadingList(title: String, urlString: String) -> Bool {
        guard !readingList.contains(where: { $0.urlString == urlString }) else { return false }
        readingList.append(ReadingListItem(title: title, urlString: urlString))
        saveReadingList()
        return true
    }
    func removeReadingList(id: UUID) {
        readingList.removeAll { $0.id == id }
        saveReadingList()
    }
    func setReadingListRead(id: UUID, read: Bool) {
        guard let idx = readingList.firstIndex(where: { $0.id == id }) else { return }
        readingList[idx].read = read
        saveReadingList()
    }
    func clearReadItems() {
        readingList.removeAll { $0.read }
        saveReadingList()
    }

    init() {
        passwords.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        blockStats.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        load()
        loadBrowserSettings()
        loadBrowserHistory()
        loadReadingList()
        startTimers()
        // Sambungkan sesi download background SEGERA di setiap
        // peluncuran (termasuk saat sistem membangunkan app untuk
        // event sesi): tanpa ini, tugas baru setelah kill gagal
        // -997 massal. Rekonsiliasi tugas yatim jalan di dalamnya.
        BackgroundDownloadSession.ensureSession(settings: settings)
        if settings.autoResumeOnLaunch {
            for item in items where item.state == .downloading || item.state == .queued {
                if item.state == .downloading { updateItem(item.id) { $0.state = .queued } }
            }
            // Resume previously-downloading items only if scheduler allows.
            if schedulerAllowsNow() {
                for item in items where item.state == .queued {
                    // Only auto-resume items that were mid-download (have progress or segments).
                    if item.downloadedBytes > 0 || !item.segments.isEmpty { start(id: item.id) }
                }
            }
        }
        requestNotifications()
        // Adopsi Live Activity lama / akhiri yang basi saat app dibuka
        // (didSet tidak jalan selama init). Bukan di Mac (v1.1.9).
        #if !targetEnvironment(macCatalyst)
        syncLiveActivity()
        #endif
    }

    /// Selaraskan Live Activity (Dynamic Island + Lock Screen) dengan
    /// status unduhan. iOS 16.2+: API ActivityContent-nya baru ada
    /// di 16.2 (gating 16.1 menggagalkan compile run #287).
    /// Tidak ada di Mac (Catalyst, v1.1.9): ActivityKit tidak tersedia.
    #if !targetEnvironment(macCatalyst)
    private func syncLiveActivity() {
        if #available(iOS 16.2, *) {
            DownloadLiveActivityCenter.shared.sync(items: items)
        }
    }
    #endif

    // MARK: - Persistence
    struct SavedState: Codable { var items: [DownloadItem]; var settings: AppSettings }

    /// Tugas tulis tertunda untuk debounce save(): ticker progres
    /// 250ms memanggil save() lewat updateItem, dan tanpa debounce
    /// JSON state penuh di-encode + ditulis di main thread 4x/detik
    /// per unduhan (audit shell M2).
    private var saveTask: Task<Void, Never>?
    private var settingsSaveTask: Task<Void, Never>?

    func save() {
        saveTask?.cancel()
        let snapshot = SavedState(items: items, settings: settings)
        saveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: stateURL, options: .atomic)
            }
        }
    }

    /// Tulis sinkron segera (dipanggil saat app ke background):
    /// debounce di atas bisa kehilangan mutasi terakhir kalau proses
    /// ditangguhkan sebelum jeda 0,5 dtk habis.
    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        let state = SavedState(items: items, settings: settings)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }

    /// Decode toleran per elemen: satu entri rusak dilewati, sisanya
    /// selamat (audit shell M3). Mengembalikan nil kalau tingkat
    /// atasnya bukan array JSON sama sekali (file terpotong/rusak).
    private static func decodeLossyElements<T: Decodable>(_ type: T.Type, _ raw: [Any]) -> (good: [T], bad: Int) {
        var good: [T] = []
        var bad = 0
        let decoder = JSONDecoder()
        for element in raw {
            guard let elData = try? JSONSerialization.data(withJSONObject: element),
                  let decoded = try? decoder.decode(T.self, from: elData) else {
                bad += 1
                continue
            }
            good.append(decoded)
        }
        return (good, bad)
    }

    private static func decodeLossyArray<T: Decodable>(_ type: T.Type, from data: Data) -> (good: [T], bad: Int)? {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return nil }
        return decodeLossyElements(type, raw)
    }

    /// Pindahkan file state yang rusak total ke nama karantina
    /// bertanda waktu, supaya save() berikutnya tidak menimpa bukti
    /// kerusakannya tanpa jejak (audit shell M3).
    private func quarantineCorruptFile(at url: URL, label: String) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let dest = url.deletingPathExtension().appendingPathExtension("corrupt-\(stamp).json")
        try? FileManager.default.moveItem(at: url, to: dest)
        MJRLog("[STATE] \(label) rusak total, dikarantina ke \(dest.lastPathComponent); mulai kosong")
    }

    private func load() {
        guard let data = try? Data(contentsOf: stateURL) else { return }
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            quarantineCorruptFile(at: stateURL, label: "state unduhan")
            return
        }
        if let rawItems = top["items"] as? [Any] {
            let (good, bad) = Self.decodeLossyElements(DownloadItem.self, rawItems)
            if bad > 0 { MJRLog("[STATE] \(bad) item unduhan rusak dilewati, \(good.count) selamat") }
            items = good
        }
        if let rawSettings = top["settings"],
           let settingsData = try? JSONSerialization.data(withJSONObject: rawSettings),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: settingsData) {
            settings = decoded
        } else if top["settings"] != nil {
            MJRLog("[STATE] settings dalam state rusak, pakai default")
        }
        // S4: plaintext debrid keys from older installs move to the
        // Keychain once; the settings fields stay empty afterwards.
        if MJRSecrets.migrateDebridKeys(settings: &settings) { save() }
        // A relaunch must never show a stale "downloading" state.
        for i in items.indices where items[i].state == .downloading { items[i].state = .paused }
    }

    func updateItem(_ id: UUID, _ mutate: (inout DownloadItem) -> Void) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[idx])
        save()
    }
    func item(_ id: UUID) -> DownloadItem? { items.first(where: { $0.id == id }) }

    /// Strips tracking/token junk from a file name derived from a URL.
    /// Some hosts append tokens to the download path itself, e.g.
    /// `kingkongtv-v1.5.apk&k=f5d018...`, which `lastPathComponent`
    /// keeps verbatim (there is no `?` for URL parsing to strip). The
    /// name must end at the file extension: keep the name through the
    /// end of the extension run and drop a following `&...`/`;...`
    /// parameter, plus any `?...`/`#...` leftovers.
    static func cleanFileName(_ raw: String) -> String {
        var name = raw.removingPercentEncoding ?? raw
        if let cut = name.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            name = String(name[..<cut])
        }
        if let dot = name.lastIndex(of: ".") {
            let afterDot = name.index(after: dot)
            if afterDot < name.endIndex {
                let extEnd = name[afterDot...].firstIndex(where: { !$0.isLetter && !$0.isNumber }) ?? name.endIndex
                if extEnd < name.endIndex, name[extEnd] == "&" || name[extEnd] == ";" {
                    name = String(name[..<extEnd])
                }
            }
        } else if let cut = name.firstIndex(where: { $0 == "&" || $0 == ";" }) {
            name = String(name[..<cut])
        }
        name = name.replacingOccurrences(of: "/", with: "_")
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "download" : trimmed
    }

    /// Presigned/CDN URLs (e.g. GitHub release assets served from
    /// objects.githubusercontent.com) carry the real filename only in
    /// the `response-content-disposition` query item; the path itself
    /// is an opaque id. Returns the declared filename, if any.
    static func fileNameFromResponseDispositionQuery(_ url: URL) -> String? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        for item in items where item.name == "response-content-disposition" {
            if let value = item.value, let name = DownloadEngine.fileNameFromContentDisposition(value) {
                return name
            }
        }
        return nil
    }

    // MARK: - Adding
    @discardableResult
    func addItem(urlString: String, fileName: String? = nil, category: DownloadCategory? = nil, connections: Int? = nil, checksumType: String? = nil, checksumValue: String? = nil, referer: String? = nil, startNow: Bool = true) -> DownloadItem? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme == "http" || url.scheme == "https" || url.scheme == "ftp" || url.scheme == "magnet" else {
            lastError = "URL tidak valid. Pakai http(s)://, ftp://, atau magnet:."
            return nil
        }
        if trimmed.lowercased().hasPrefix("magnet:") {
            // Magnet links are handled by the torrent flow; keep a placeholder item so the
            // user sees it in the Torrents category instead of silently dropping it.
            var item = DownloadItem(url: trimmed, fileName: fileName ?? "magnet-link.torrent", category: .torrents, state: .paused, isTorrent: true, torrentName: fileName)
            item.errorMessage = "Magnet: tempel di Tambah Torrent untuk mulai mengunduh via peer."
            items.insert(item, at: 0); save(); return item
        }
        let explicitName = fileName?.isEmpty == false ? fileName! : nil
        let rawName = explicitName ?? (url.lastPathComponent.isEmpty || url.lastPathComponent == "/" ? "download" : url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent)
        var name = DownloadStore.cleanFileName(rawName)
        // The server-declared filename in the URL beats a guessed path
        // name (opaque CDN ids), but never a name the user typed.
        if explicitName == nil, let cdName = DownloadStore.fileNameFromResponseDispositionQuery(url) {
            name = DownloadStore.cleanFileName(cdName)
        }
        // Unik sejak awal (antre + disk): dua unduhan bernama sama
        // tidak boleh berbagi .part / target merge (audit M4).
        name = uniqueDownloadFileName(name)
        let cat = category ?? DownloadCategory.from(fileName: name, mime: nil)
        var item = DownloadItem(url: trimmed, fileName: name, category: cat, state: settings.startPaused ? .paused : .queued, connections: connections ?? settings.maxConnections, referer: referer, userAgent: settings.userAgent, checksumType: checksumType, checksumValue: checksumValue, site: url.host, sourceURL: trimmed)
        item.userAgent = settings.userAgent
        // YouTube refresh keys: the watch id from the referer plus the
        // format itag from the signed URL itself (googlevideo URLs
        // always carry itag=). Set for every queue path at once, here.
        if let ref = referer, let refURL = URL(string: ref),
           let vid = YouTubeExtraction.videoID(from: refURL) {
            item.youTubeVideoID = vid
            if let itagStr = URLComponents(string: trimmed)?.queryItems?.first(where: { $0.name == "itag" })?.value,
               let itag = Int(itagStr) {
                item.youTubeItag = itag
            }
        }
        items.insert(item, at: 0)
        save()
        if startNow && !settings.startPaused && schedulerAllowsNow() { start(id: item.id) }
        return item
    }

    /// Registers a file that is already on disk in the Downloads
    /// folder (blob fetch, HLS concat) as a completed queue item, so
    /// it shows in the Downloads tab like any finished download.
    func registerCompletedFile(at fileURL: URL, sourceURL: String, fileName: String) {
        var item = DownloadItem(url: sourceURL, fileName: fileName,
                                category: DownloadCategory.from(fileName: fileName, mime: nil),
                                state: .completed,
                                totalBytes: (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? 0,
                                completedAt: Date(), site: URL(string: sourceURL)?.host)
        item.downloadedBytes = item.totalBytes ?? 0
        items.insert(item, at: 0)
        save()
    }

    /// File name in the Downloads folder that does not collide with an
    /// existing file ("video (2).mp4" style) — or with another queued
    /// item's name. Two downloads sharing one name used to share one
    /// `.part` file and one merge target and corrupt each other
    /// (audit v1.2.46 M4); uniqueness must hold from `addItem` on,
    /// not only at finish time.
    func uniqueDownloadFileName(_ name: String) -> String {
        let clean = DownloadStore.cleanFileName(name)
        var candidate = clean
        var n = 2
        let takenNames = Set(items.map { $0.fileName })
        while FileManager.default.fileExists(atPath: downloadsDir.appendingPathComponent(candidate).path) || takenNames.contains(candidate) {
            let stem = (clean as NSString).deletingPathExtension
            let ext = (clean as NSString).pathExtension
            candidate = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            n += 1
        }
        return candidate
    }

    func filteredItems() -> [DownloadItem] {
        items.filter { item in
            let catOK = selectedCategory == .all || item.category == selectedCategory
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            let searchOK = q.isEmpty || item.fileName.localizedCaseInsensitiveContains(q) || item.url.localizedCaseInsensitiveContains(q)
            return catOK && searchOK
        }
    }
    func count(for category: DownloadCategory) -> Int {
        category == .all ? items.count : items.filter { $0.category == category }.count
    }

    // MARK: - Control
    func start(id: UUID) {
        guard let item = item(id), item.state != .downloading, item.state != .completed else { return }
        guard activeTasks[id] == nil else { return }
        if activeDownloadsCount() >= settings.maxConcurrentDownloads {
            updateItem(id) { $0.state = .queued; $0.errorMessage = nil }
            return
        }
        updateItem(id) { $0.state = .downloading; $0.errorMessage = nil }
        let task = Task { await self.runDownload(id: id) }
        activeTasks[id] = task
    }
    func pause(id: UUID) {
        activeTasks[id]?.cancel()
        activeTasks[id] = nil
        updateItem(id) { if $0.state == .downloading || $0.state == .queued { $0.state = .paused } }
    }
    func pauseAll() { for item in items where item.state == .downloading { pause(id: item.id) } }
    func startAll() {
        for item in items where item.state == .paused || item.state == .queued { start(id: item.id) }
    }
    func retry(id: UUID) {
        // Batalkan dulu task yang masih jalan sebelum menghapus
        // file segmen: retry lama menghapus segmen di bawah task
        // aktif dan merusak unduhan (audit v1.2.46 M5). pause()
        // membatalkan task-nya; retry ditolak kalau task masih
        // tercatat aktif.
        pause(id: id)
        guard activeTasks[id] == nil else { return }
        updateItem(id) { $0.state = .queued; $0.errorMessage = nil; $0.downloadedBytes = 0; $0.segments = []; $0.checksumVerified = nil }
        removeSegmentFiles(id: id)
        start(id: id)
    }
    func remove(id: UUID, deleteFile: Bool = false) {
        pause(id: id)
        if deleteFile, let item = item(id) {
            try? FileManager.default.removeItem(at: downloadsDir.appendingPathComponent(item.fileName))
        }
        removeSegmentFiles(id: id)
        items.removeAll { $0.id == id }
        save()
    }
    func activeDownloadsCount() -> Int { items.filter { $0.state == .downloading }.count }

    // MARK: - Cache
    /// Bytes held by temporary download data: segment files plus
    /// `.part` files waiting to resume.
    func downloadCacheSize() -> Int64 {
        var total: Int64 = 0
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: segmentsDir, includingPropertiesForKeys: nil) {
            for f in files { total += (try? fm.attributesOfItem(atPath: f.path)[.size] as? Int64) ?? 0 }
        }
        if let files = try? fm.contentsOfDirectory(at: downloadsDir, includingPropertiesForKeys: nil) {
            for f in files where f.pathExtension == "part" {
                total += (try? fm.attributesOfItem(atPath: f.path)[.size] as? Int64) ?? 0
            }
        }
        return total
    }

    /// Deletes orphaned temp files: `.part` files with no live (not
    /// completed) download of that name, and segment files whose
    /// download id is gone. `.part` files of queued/paused/failed
    /// downloads are kept so they can still resume. Also drops the
    /// shared URL cache. Returns bytes freed.
    @discardableResult
    func clearDownloadCache() -> Int64 {
        let fm = FileManager.default
        var freed: Int64 = 0
        let livePartNames = Set(items.filter { $0.state != .completed }.map { $0.fileName + ".part" })
        if let files = try? fm.contentsOfDirectory(at: downloadsDir, includingPropertiesForKeys: nil) {
            for f in files where f.pathExtension == "part" && !livePartNames.contains(f.lastPathComponent) {
                freed += (try? fm.attributesOfItem(atPath: f.path)[.size] as? Int64) ?? 0
                try? fm.removeItem(at: f)
            }
        }
        let liveIDs = Set(items.filter { $0.state != .completed }.map { $0.id.uuidString })
        if let files = try? fm.contentsOfDirectory(at: segmentsDir, includingPropertiesForKeys: nil) {
            for f in files {
                let base = f.lastPathComponent.components(separatedBy: ".seg").first ?? ""
                if !liveIDs.contains(base) {
                    freed += (try? fm.attributesOfItem(atPath: f.path)[.size] as? Int64) ?? 0
                    try? fm.removeItem(at: f)
                }
            }
        }
        URLCache.shared.removeAllCachedResponses()
        return freed
    }

    /// Runs `body` up to 3 times, retrying transient failures: a
    /// connection dropped by the server mid-download must not kill
    /// the whole download. Cancellation is never retried. Static so
    /// segment tasks can use it without capturing the store.
    static func withDownloadRetry(_ body: () async throws -> Void) async throws {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            attempt += 1
            do {
                try await body()
                return
            } catch {
                if Task.isCancelled { throw error }
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { throw error }
                if attempt >= 3 { throw error }
                try await Task.sleep(nanoseconds: 500_000_000 * UInt64(attempt))
            }
        }
    }

    // MARK: - Engine orchestration
    private enum DownloadAttemptOutcome {
        case done
        case needsRefresh(Error)
    }

    /// One download run, with at most ONE signed-URL refresh: when an
    /// attempt dies with HTTP 403/410, the URL is refreshed and the
    /// attempt runs again against the fresh URL — re-extracted for
    /// the same format (same itag) on a YouTube item, or re-probed
    /// from the stored original URL on any other item whose signed
    /// URL expired. Anything else, and the attempt's own
    /// failed/paused handling stands.
    private func runDownload(id: UUID) async {
        var refreshed = false
        attemptLoop: while true {
            switch await runDownloadAttempt(id: id) {
            case .done:
                break attemptLoop
            case .needsRefresh(let error):
                guard !refreshed else {
                    await MainActor.run {
                        self.updateItem(id) { $0.state = .failed; $0.errorMessage = error.localizedDescription; $0.speedBytesPerSec = 0 }
                    }
                    notify(title: "Download gagal", body: item(id)?.fileName ?? "")
                    break attemptLoop
                }
                refreshed = true
                if await applyFreshYouTubeURL(id: id) { continue attemptLoop }
                if await applyFreshSignedURL(id: id) { continue attemptLoop }
                await MainActor.run {
                    self.updateItem(id) { $0.state = .failed; $0.errorMessage = error.localizedDescription; $0.speedBytesPerSec = 0 }
                }
                notify(title: "Download gagal", body: item(id)?.fileName ?? "")
                break attemptLoop
            }
        }
        await MainActor.run { self.activeTasks[id] = nil }
    }

    /// Swaps a 403'd YouTube item's URL for a freshly extracted signed
    /// URL of the same format, clearing the probe/segments so the next
    /// attempt re-probes and rebuilds ranges against the new URL. The
    /// single-stream .part file is kept (same bytes for the same itag).
    /// False when there is nothing refreshable or extraction yields no
    /// new URL.
    private func applyFreshYouTubeURL(id: UUID) async -> Bool {
        guard let item = item(id), let vid = item.youTubeVideoID, let itag = item.youTubeItag,
              let fresh = await YouTubeExtraction.freshURL(videoID: vid, itag: itag),
              !fresh.isEmpty, fresh != item.url else { return false }
        await MainActor.run {
            self.updateItem(id) {
                $0.url = fresh
                $0.totalBytes = nil
                $0.segments = []
                $0.errorMessage = nil
            }
        }
        removeSegmentFiles(id: id)
        return true
    }

    /// Refreshes a 403'd/410'd non-YouTube item by re-probing its
    /// stored original URL: the probe follows the redirect again
    /// and yields a fresh signed URL. On-disk segment bytes are
    /// kept when the fresh total matches (see probeAndAdoptFreshURL).
    /// False when there is no stored original URL, the probe fails,
    /// or it yields the URL already stored.
    private func applyFreshSignedURL(id: UUID) async -> Bool {
        guard let item = item(id), let source = item.sourceURL,
              let probeURL = URL(string: source) else { return false }
        return await probeAndAdoptFreshURL(id: id, probeURL: probeURL)
    }

    /// Probes `probeURL` (an original, pre-redirect URL) and adopts
    /// the fresh final URL it redirects to. Segment files are kept
    /// only when the fresh total equals the stored total and the
    /// server still supports ranges; otherwise the segments are
    /// dropped so the next attempt rebuilds them against the new
    /// URL instead of merging bytes from a different file. A stale
    /// stored filename carrying "; filename=..." is cleaned only
    /// when segments are kept: the single-stream .part file is
    /// named after the filename, so renaming there would orphan
    /// the bytes already downloaded. Only hosts are logged, never
    /// URL values (signed URLs carry tokens).
    private func probeAndAdoptFreshURL(id: UUID, probeURL: URL) async -> Bool {
        guard let item = item(id) else { return false }
        let oldTotal = item.totalBytes
        let oldSegments = item.segments
        let oldHost = URL(string: item.url)?.host ?? "-"
        let probe: ProbeResult
        do {
            probe = try await DownloadEngine.probe(url: probeURL, settings: settings, referer: item.referer)
        } catch {
            return false
        }
        let freshURLString = probe.finalURL.absoluteString
        guard freshURLString != item.url else { return false }
        let keepSegments = oldTotal != nil && probe.totalBytes == oldTotal && probe.acceptRanges && !oldSegments.isEmpty
        let newHost = probe.finalURL.host ?? "-"
        await MainActor.run {
            self.updateItem(id) {
                $0.url = freshURLString
                $0.totalBytes = probe.totalBytes
                $0.resumeSupported = probe.acceptRanges
                $0.mimeType = probe.mimeType
                $0.errorMessage = nil
                if keepSegments {
                    $0.fileName = DownloadStore.cleanFileName($0.fileName)
                }
                if !keepSegments { $0.segments = [] }
            }
        }
        if !keepSegments, !oldSegments.isEmpty { removeSegmentFiles(id: id) }
        MJRLog("[DL] refresh url \(oldHost) -> \(newHost) segmenDipertahankan=\(keepSegments)")
        return true
    }

    /// Manual recovery for a failed item whose stored URL is dead
    /// and whose original URL was never saved (items created before
    /// v1.0.28): the user pastes the original link, it is probed
    /// for a fresh URL, and on-disk segment bytes are kept when the
    /// total matches. Returns an error message when the link cannot
    /// be used, nil on success. The item is left paused; the user
    /// resumes it explicitly.
    func relinkItem(id: UUID, urlString: String) async -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let probeURL = URL(string: trimmed), probeURL.scheme == "http" || probeURL.scheme == "https" else {
            return "URL tidak valid. Pakai http(s)://."
        }
        guard let item = item(id) else { return "Unduhan tidak ditemukan." }
        if trimmed == item.url {
            return "URL ini sama dengan alamat yang tersimpan (yang sudah 403). Tempel tautan ASAL halaman unduhannya, bukan alamat hasil redirect."
        }
        guard await probeAndAdoptFreshURL(id: id, probeURL: probeURL) else {
            return "Tautan ini tidak memberi alamat unduhan yang segar. Periksa tautannya, lalu coba lagi."
        }
        await MainActor.run {
            self.updateItem(id) {
                $0.sourceURL = trimmed
                if $0.state == .failed { $0.state = .paused }
            }
        }
        return nil
    }

    private func isRefreshableURLError(_ error: Error, id: UUID) -> Bool {
        let nsErr = error as NSError
        guard nsErr.domain == "MJRDownload", nsErr.code == 403 || nsErr.code == 410 else { return false }
        guard let item = item(id) else { return false }
        if item.youTubeVideoID != nil, item.youTubeItag != nil { return true }
        // A non-YouTube item is recoverable when its original URL
        // is stored: re-probing it yields a fresh signed URL.
        return item.sourceURL != nil
    }

    /// Byte unduhan yang benar-benar ada di disk (file segmen / .part).
    /// Dipakai meluruskan progres: counter ticker menghitung byte yang
    /// ditulis daemon ke file temp (didWriteData), bukan byte yang
    /// menempel di file segmen — tugas yang dibatalkan setelah menulis
    /// temp membuat baris menampilkan 100% padahal ada segmen 0 byte.
    private func diskDownloadedBytes(id: UUID) -> Int64 {
        guard let item = item(id) else { return 0 }
        if !item.segments.isEmpty {
            var total: Int64 = 0
            for seg in item.segments {
                let size = (try? FileManager.default.attributesOfItem(atPath: segmentsDir.appendingPathComponent(seg.fileName).path)[.size] as? Int64) ?? 0
                total += min(size, seg.end - seg.start + 1)
            }
            return total
        }
        return (try? FileManager.default.attributesOfItem(atPath: downloadsDir.appendingPathComponent(item.fileName + ".part").path)[.size] as? Int64) ?? 0
    }

    private func runDownloadAttempt(id: UUID) async -> DownloadAttemptOutcome {
        guard var item = item(id) else { return .done }
        let settingsSnapshot = settings
        let limiter = SpeedLimiter(limitKBps: settingsSnapshot.speedLimitKBps)
        let counter = ProgressCounter()
        counter.reset(to: item.downloadedBytes)

        // Progress ticker: segment callbacks only bump the counter (background-safe);
        // this task publishes to the UI on the main actor.
        let ticker = Task {
            var lastTotal = counter.total
            var lastTime = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                let now = Date()
                let total = counter.total
                let dt = now.timeIntervalSince(lastTime)
                let speed = dt > 0 ? Double(total - lastTotal) / dt : 0
                lastTotal = total; lastTime = now
                await MainActor.run {
                    self.updateItem(id) { $0.downloadedBytes = total; $0.speedBytesPerSec = speed }
                }
            }
        }
        defer { ticker.cancel() }

        do {
            // PO token (Proof of Origin), wired at the googlevideo
            // request step only: YouTubeKit owns the Innertube player
            // request opaquely, so the player body cannot carry
            // serviceIntegrityDimensions.poToken here — the token
            // rides as pot= on the GVS URLs instead. A failed mint
            // never blocks the download: it proceeds exactly as
            // before, without a token. Only the token's length is
            // logged, never its value.
            var poToken: String?
            if let vid = item.youTubeVideoID {
                do {
                    poToken = try await PoTokenService.shared.token(for: vid)
                    MJRLog("[PO] mint ok len=\(poToken?.count ?? 0) videoID=\(vid)")
                } catch {
                    MJRLog("[PO] mint gagal (\(error.localizedDescription)), lanjut tanpa token videoID=\(vid)")
                    poToken = nil
                }
            }
            guard let baseURL = URL(string: item.url) else {
                // Satu URL rusak di state tersimpan tidak boleh
                // men-crash seluruh aplikasi (audit v1.2.46 M13):
                // gagalkan item ini dengan pesan yang jelas.
                throw NSError(domain: "MJRDownload", code: -1, userInfo: [NSLocalizedDescriptionKey: "URL unduhan tidak valid dan tidak bisa diurai."])
            }
            let url = baseURL.appendingPoToken(poToken)
            // Probe once if we do not know the size yet.
            if item.totalBytes == nil {
                let probe = try await DownloadEngine.probe(url: url, settings: settingsSnapshot, referer: item.referer)
                await MainActor.run {
                    self.updateItem(id) {
                        $0.totalBytes = probe.totalBytes
                        $0.resumeSupported = probe.acceptRanges
                        // Clean the name (tokens like &k=... appended to
                        // the path by some hosts) and prefer the server's
                        // Content-Disposition filename when the URL gave
                        // us nothing usable.
                        $0.fileName = DownloadStore.cleanFileName($0.fileName)
                        if let fn = probe.fileName {
                            let cdName = DownloadStore.cleanFileName(fn)
                            // The server's declared filename wins when the
                            // URL gave us nothing usable (a bare id with
                            // no extension, e.g. a CDN object id) or
                            // nothing at all.
                            let currentExt = ($0.fileName as NSString).pathExtension
                            // An opaque id WITH an extension (e.g. a GitHub
                            // artifact storage hash like b1dab676…299a1927f6d.zip)
                            // is just as unusable as no name at all: the
                            // server's declared filename wins for it too.
                            let stem = ($0.fileName as NSString).deletingPathExtension
                            let looksLikeOpaqueID = stem.count >= 32 && stem.allSatisfy(\.isHexDigit)
                            if $0.fileName == "download" || $0.fileName.isEmpty || currentExt.isEmpty || looksLikeOpaqueID {
                                $0.fileName = cdName
                            }
                        }
                        $0.mimeType = probe.mimeType
                        $0.category = DownloadCategory.from(fileName: $0.fileName, mime: probe.mimeType)
                        $0.url = probe.finalURL.absoluteString
                    }
                }
                item = self.item(id) ?? item
            }
            // The probe may have followed a 302 to another googlevideo
            // host; segment requests must use the URL the server
            // actually answered on (stored back into item.url), not
            // the pre-probe URL. Re-attach pot= here: the redirect
            // may have dropped the query item, and appendingPoToken
            // is a no-op when it survived.
            let effectiveURL = (URL(string: item.url) ?? url).appendingPoToken(poToken)
            guard let total = item.totalBytes, item.resumeSupported, total > 1_048_576 else {
                // Single-stream download straight into a .part file (resumable when the server allows it).
                let partURL = downloadsDir.appendingPathComponent(item.fileName + ".part")
                // If we already have the full file, skip straight to finishing.
                // (guard-bound `total` is not in scope inside the guard's else block.)
                if let totalBytes = item.totalBytes {
                    let existing = (try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? Int64) ?? 0
                    if existing >= totalBytes {
                        try await finishDownload(id: id, partURL: partURL)
                        return .done
                    }
                }
                // Retry a dropped connection from the on-disk size, so a
                // retry resumes instead of duplicating bytes. Total yang
                // tidak diketahui + .part yang sudah terisi TIDAK BOLEH
                // memakai range 1-byte (existingNow...existingNow):
                // itu memotong hasil. Hapus .part dan unduh ulang
                // utuh (audit v1.2.46 M3).
                counter.reset(to: (try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? Int64) ?? 0)
                try await DownloadStore.withDownloadRetry {
                    let existingNow = (try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? Int64) ?? 0
                    var retryRange: ClosedRange<Int64>?
                    if existingNow > 0, let total = item.totalBytes {
                        retryRange = existingNow...total
                    } else if existingNow > 0 {
                        try? FileManager.default.removeItem(at: partURL)
                        counter.reset(to: 0)
                        retryRange = nil
                    }
                    _ = try await DownloadEngine.downloadRange(url: effectiveURL, range: retryRange, destination: partURL, settings: settingsSnapshot, referer: item.referer, limiter: limiter, onBytes: { counter.add($0) }, restartWholeOnRangeIgnored: true)
                }
                try await finishDownload(id: id, partURL: partURL)
                return .done
            }

            // Segmented download.
            // googlevideo (YouTube) signed URLs get ONE stream: the
            // .176 cap of 2 parallel Range streams still 403s every
            // segment at 0 bytes on device (.183 logs: probe 206,
            // every segment 403), while a single stream is the
            // player-like shape. If one stream also 403s, the lever
            // left is the in-page fetch, not request shape.
            let isGoogleVideo = effectiveURL.host?.hasSuffix("googlevideo.com") == true
            let wanted = isGoogleVideo ? 1 : max(1, min(60, item.connections))
            // Jangan pecah file kecil jadi puluhan segmen: segmen di
            // bawah ~2 MB hanya menambah handshake dan tugas daemon
            // tanpa menambah kecepatan — unduhan 5 MB dengan 60
            // koneksi terasa putus-putus di perangkat, sementara
            // file besar tetap memakai sampai 60 segmen.
            let connections = max(1, min(wanted, Int(total / 2_097_152)))
            var segments = item.segments
            if isGoogleVideo && segments.count > connections {
                // Segments built under the old 8-connection layout do
                // not match the capped layout; drop them (and their
                // files) so the download restarts cleanly with 1 stream.
                removeSegmentFiles(id: id)
                segments = []
            }
            if segments.isEmpty {
                let chunk = total / Int64(connections)
                segments = (0..<connections).map { i in
                    let start = Int64(i) * chunk
                    let end = (i == connections - 1) ? total - 1 : start + chunk - 1
                    return SegmentState(start: start, end: end, downloaded: 0, isDone: false, fileName: "\(id.uuidString).seg\(i)")
                }
                await MainActor.run { self.updateItem(id) { $0.segments = segments } }
            }
            // Refresh each segment's downloaded count from its on-disk file.
            for i in segments.indices {
                let segURL = segmentsDir.appendingPathComponent(segments[i].fileName)
                let size = (try? FileManager.default.attributesOfItem(atPath: segURL.path)[.size] as? Int64) ?? 0
                segments[i].downloaded = min(size, segments[i].end - segments[i].start + 1)
                segments[i].isDone = segments[i].downloaded >= (segments[i].end - segments[i].start + 1)
            }
            // Pemulihan: merge sebelumnya selesai menulis .part
            // lengkap tapi app membeku/terbunuh sebelum
            // finishDownload — segmen sudah dihapus, .part utuh.
            // Jangan unduh ulang semuanya: selesaikan dari .part.
            let existingPartURL = downloadsDir.appendingPathComponent(item.fileName + ".part")
            let existingPartSize = (try? FileManager.default.attributesOfItem(atPath: existingPartURL.path)[.size] as? Int64) ?? 0
            if existingPartSize >= total {
                let anySegmentFileExists = segments.contains { FileManager.default.fileExists(atPath: segmentsDir.appendingPathComponent($0.fileName).path) }
                if !anySegmentFileExists {
                    MJRLog("[DL] RECOVER part lengkap (\(existingPartSize)/\(total)) tanpa segmen, selesaikan langsung")
                    try await finishDownload(id: id, partURL: existingPartURL)
                    return .done
                }
            }
            await MainActor.run { self.updateItem(id) { $0.segments = segments } }
            // Baseline progres dari disk, bukan dari nilai tersimpan
            // yang bisa membengkak oleh byte temp yang dibatalkan.
            counter.reset(to: segments.reduce(0) { $0 + $1.downloaded })

            // Batalkan tugas yatim (dari bangun-background) yang
            // menarget file item ini, sebelum tugas baru dibuat:
            // tanpa ini dua penulis bisa append ke satu file segmen.
            let orphanNames = Set(segments.map { $0.fileName } + [item.fileName + ".part"])
            await withCheckedContinuation { cont in
                BackgroundDownloadSession.cancelOrphanTasks(in: BackgroundDownloadSession.session(settings: settingsSnapshot), fileNames: orphanNames) {
                    cont.resume()
                }
            }
            let segDir = segmentsDir
            let downloadURL = effectiveURL
            let refererValue = item.referer
            try await withThrowingTaskGroup(of: Void.self) { group in
                for seg in segments where !seg.isDone {
                    group.addTask {
                        let segURL = segDir.appendingPathComponent(seg.fileName)
                        // Segmen besar diambil per sub-bagian 8 MB:
                        // kalau koneksi putus (pindah WiFi/seluler),
                        // temp daemon yang hilang paling banyak satu
                        // sub-bagian, bukan seluruh segmen 44 MB —
                        // dan byte mendarat ke file segmen tiap
                        // sub-bagian selesai, bukan hanya di akhir
                        // segmen. Retry tetap meminta ulang dari
                        // ukuran file di disk.
                        try await DownloadStore.withDownloadRetry {
                            while true {
                                try Task.checkCancellation()
                                let size = (try? FileManager.default.attributesOfItem(atPath: segURL.path)[.size] as? Int64) ?? 0
                                let from = seg.start + min(size, seg.end - seg.start + 1)
                                guard from <= seg.end else { return }
                                let chunkEnd = min(seg.end, from + 8_388_607)
                                _ = try await DownloadEngine.downloadRange(url: downloadURL, range: from...chunkEnd, destination: segURL, settings: settingsSnapshot, referer: refererValue, limiter: limiter, onBytes: { counter.add($0) })
                            }
                        }
                    }
                }
                try await group.waitForAll()
            }
            // Selaraskan progres dari disk sebelum verifikasi: byte
            // temp yang dibatalkan tidak boleh membuat baris
            // menampilkan 100% padahal ada segmen yang kosong.
            for i in segments.indices {
                let segURL = segDir.appendingPathComponent(segments[i].fileName)
                let size = (try? FileManager.default.attributesOfItem(atPath: segURL.path)[.size] as? Int64) ?? 0
                segments[i].downloaded = min(size, segments[i].end - segments[i].start + 1)
                segments[i].isDone = segments[i].downloaded >= (segments[i].end - segments[i].start + 1)
            }
            let diskTotal = segments.reduce(0) { $0 + $1.downloaded }
            counter.reset(to: diskTotal)
            await MainActor.run { self.updateItem(id) { $0.segments = segments; $0.downloadedBytes = diskTotal } }
            // JANGAN gabung dari segmen yang belum lengkap: grup
            // task tidak menjamin semua anak sukses, dan menggabung
            // apa adanya menghasilkan file terpotong yang dinyatakan
            // Completed (bug build lama: zip 5,3 MB "selesai" di
            // 3,7 MB / 70%). Segmen yang pendek melempar di sini:
            // status jadi gagal, file segmen tetap di disk, dan
            // lanjutkan melengkapi dari ukuran disk seperti biasa.
            for seg in segments {
                let segURL = segDir.appendingPathComponent(seg.fileName)
                let size = (try? FileManager.default.attributesOfItem(atPath: segURL.path)[.size] as? Int64) ?? 0
                let expected = seg.end - seg.start + 1
                guard size >= expected else {
                    throw NSError(domain: "MJRDownload", code: -1, userInfo: [NSLocalizedDescriptionKey: "Segmen tidak lengkap (\(size)/\(expected) byte); unduhan gagal, bukan selesai."])
                }
            }
            // Merge segments in order — DI LUAR main actor.
            // DownloadStore is @MainActor, jadi salinan 2,64 GB yang
            // inline di sini membekukan seluruh UI tepat di 100%
            // (laporan perangkat 1 Des 2026: app tak bisa disentuh,
            // unduhan tak pernah selesai). Salinan kini jalan
            // detached; UI tetap responsif dan jeda tetap bekerja
            // selama merge berjalan.
            let partURL = downloadsDir.appendingPathComponent(item.fileName + ".part")
            MJRLog("[DL] MERGE start segments=\(segments.count) total=\(total)")
            let mergeSegURLs = segments.map { segmentsDir.appendingPathComponent($0.fileName) }
            let mergeSegLens = segments.map { $0.end - $0.start + 1 }
            // Teruskan pembatalan ke task detached: tanpa ini, Jeda
            // saat merge tidak berpengaruh — merge tetap selesai dan
            // item dinyatakan Completed (audit m2).
            let mergeTask = Task.detached(priority: .userInitiated) {
                try DownloadStore.mergeSegments(mergeSegURLs, lengths: mergeSegLens, into: partURL)
            }
            try await withTaskCancellationHandler {
                try await mergeTask.value
            } onCancel: {
                mergeTask.cancel()
            }
            MJRLog("[DL] MERGE done partBytes=\((try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? Int64) ?? -1)")
            removeSegmentFiles(id: id)
            try await finishDownload(id: id, partURL: partURL)
        } catch is CancellationError {
            let diskBytes = diskDownloadedBytes(id: id)
            await MainActor.run { self.updateItem(id) { if $0.state == .downloading { $0.state = .paused }; $0.downloadedBytes = diskBytes } }
            return .done
        } catch {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                let diskBytes = diskDownloadedBytes(id: id)
                await MainActor.run { self.updateItem(id) { if $0.state == .downloading { $0.state = .paused }; $0.downloadedBytes = diskBytes } }
                return .done
            }
            if isRefreshableURLError(error, id: id) {
                return .needsRefresh(error)
            }
            let diskBytes = diskDownloadedBytes(id: id)
            await MainActor.run {
                self.updateItem(id) { $0.state = .failed; $0.errorMessage = error.localizedDescription; $0.speedBytesPerSec = 0; $0.downloadedBytes = diskBytes }
            }
            notify(title: "Download gagal", body: item.fileName)
            return .done
        }
        return .done
    }

    /// Gabung file segmen ke .part, DI LUAR main actor: salinan
    /// besar di main actor membekukan seluruh UI tepat di 100%.
    /// Dipanggil lewat Task.detached dari runDownloadAttempt.
    nonisolated static func mergeSegments(_ segURLs: [URL], lengths: [Int64], into partURL: URL) throws {
        if FileManager.default.fileExists(atPath: partURL.path) { try? FileManager.default.removeItem(at: partURL) }
        FileManager.default.createFile(atPath: partURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: partURL)
        for (segURL, expected) in zip(segURLs, lengths) {
            // Jeda saat merge harus dihormati (audit m2): periksa
            // pembatalan per segmen dan per potongan — merge 2,64 GB
            // tidak lagi jalan sampai selesai walau pengguna menekan
            // Jeda (pemanggil meneruskan pembatalan ke task detached).
            try Task.checkCancellation()
            let inHandle = try FileHandle(forReadingFrom: segURL)
            // Tulis tepat sepanjang segmen: file segmen yang
            // kebablasan (server mengabaikan Range) tidak boleh
            // menggandakan byte ke hasil gabungan.
            var remaining = expected
            while remaining > 0 {
                try Task.checkCancellation()
                let chunk = try inHandle.read(upToCount: Int(min(4_194_304, remaining))) ?? Data()
                if chunk.isEmpty { break }
                try outHandle.write(contentsOf: chunk)
                remaining -= Int64(chunk.count)
            }
            try inHandle.close()
        }
        try outHandle.close()
    }

    private func finishDownload(id: UUID, partURL: URL) async throws {
        guard let item = item(id) else { return }
        // Jangan pernah nyatakan selesai dari file yang pendek:
        // ukuran akhir harus mencapai total yang diketahui (bug
        // build lama: file terpotong dinyatakan Completed). Kalau
        // pendek, lempar: status jadi gagal, file .part tetap
        // utuh untuk dilanjutkan.
        if let total = item.totalBytes {
            let size = (try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? Int64) ?? 0
            guard size >= total else {
                throw NSError(domain: "MJRDownload", code: -1, userInfo: [NSLocalizedDescriptionKey: "File tidak lengkap (\(size)/\(total) byte); unduhan gagal, bukan selesai."])
            }
            if size > total {
                // Kelebihan byte (server mengabaikan Range / segmen
                // berlebih): potong tepat ke total sebelum selesai —
                // berkas ganda tidak boleh dinyatakan Completed.
                if let h = try? FileHandle(forWritingTo: partURL) {
                    try? h.truncate(atOffset: UInt64(total))
                    try? h.close()
                }
            }
        } else {
            // Total tidak diketahui dan berkas 0 byte = unduhan
            // gagal, bukan selesai: server tanpa Content-Length yang
            // menjawab badan kosong tidak boleh menghasilkan
            // Completed 0 byte (audit v1.2.46 M3).
            let size = (try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? Int64) ?? 0
            guard size > 0 else {
                throw NSError(domain: "MJRDownload", code: -1, userInfo: [NSLocalizedDescriptionKey: "Server mengirim 0 byte tanpa ukuran yang diketahui; unduhan gagal, bukan selesai."])
            }
        }
        let finalURL = downloadsDir.appendingPathComponent(item.fileName)
        // Avoid overwriting an existing file silently: add (1), (2), ...
        var dest = finalURL
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) && dest != partURL {
            let base = (item.fileName as NSString).deletingPathExtension
            let ext = (item.fileName as NSString).pathExtension
            dest = downloadsDir.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        if FileManager.default.fileExists(atPath: partURL.path) {
            if dest.path != partURL.path { try FileManager.default.moveItem(at: partURL, to: dest) }
        }
        var verified: Bool?
        if let type = item.checksumType, let expected = item.checksumValue, !expected.isEmpty {
            await MainActor.run { self.updateItem(id) { $0.state = .verifying } }
            verified = try DownloadEngine.verifyChecksum(file: dest, type: type, expected: expected)
            if verified == false {
                // Checksum tidak cocok = berkas TERBUKTI korup: jangan
                // pernah nyatakan Completed. Berkas dikarantina
                // (sufiks .checksum-failed) supaya tidak tertukar
                // dengan hasil valid, lalu gagal dengan pesan jelas
                // (audit v1.2.46 M6).
                let badURL = downloadsDir.appendingPathComponent(dest.lastPathComponent + ".checksum-failed")
                try? FileManager.default.removeItem(at: badURL)
                try? FileManager.default.moveItem(at: dest, to: badURL)
                await MainActor.run { self.updateItem(id) { $0.checksumVerified = false; $0.fileName = badURL.lastPathComponent } }
                throw NSError(domain: "MJRDownload", code: -4, userInfo: [NSLocalizedDescriptionKey: "Checksum tidak cocok — berkas yang diunduh korup dan dikarantina sebagai \(badURL.lastPathComponent)."])
            }
        }
        await MainActor.run {
            self.updateItem(id) {
                $0.state = .completed
                $0.completedAt = Date()
                $0.speedBytesPerSec = 0
                $0.downloadedBytes = $0.totalBytes ?? $0.downloadedBytes
                $0.checksumVerified = verified
                $0.fileName = dest.lastPathComponent
            }
        }
        // Auto-merge: a YouTube video + its same-base-name audio that
        // both finished in the queue (the download-time mux failed and
        // fell back to two separate files) are joined automatically,
        // so the user never has to tap "Gabung dengan audio" by hand.
        // NOTE: do NOT call item(id) here — `item` is the local
        // DownloadItem bound by the guard at the top of this
        // function, so item(id) does not resolve to the lookup
        // method (v1.0.84 build #357 failed on exactly this line).
        // Read the fresh stored item from the array instead.
        if let done = items.first(where: { $0.id == id }) {
            await autoMergeYouTubePair(for: done)
        }
        notify(title: "Download selesai", body: item.fileName)
    }

    /// Auto-merge for YouTube pairs: when a video file and its
    /// same-base-name audio file have BOTH finished downloading in
    /// the queue (the download-time mux failed and fell back to two
    /// separate files), join them into one "(gabung).mp4"
    /// automatically — the same merge as the manual "Gabung dengan
    /// audio" button, without the user having to tap it. Runs on
    /// every queue completion, in both directions (video completes
    /// first or audio completes first); skips when the merged file
    /// already exists, and keeps both source files, like the manual
    /// merge. VP9/AV1 pairs go through the same remux (transcode to
    /// H.264) as the download-time merge.
    private func autoMergeYouTubePair(for done: DownloadItem) async {
        let fm = FileManager.default
        let ext = (done.fileName as NSString).pathExtension.lowercased()
        let base = (done.fileName as NSString).deletingPathExtension
        let videoExts = ["mp4", "mov", "m4v"]
        let audioExts = ["m4a", "aac", "mp3"]
        let isVideo = videoExts.contains(ext)
        let isAudio = audioExts.contains(ext)
        guard isVideo || isAudio else { return }
        let partnerExts = isVideo ? audioExts : videoExts
        // The merged file already exists (this hook ran when the
        // partner completed first) — nothing to do.
        let mergedName = uniqueDownloadFileName("\(base) (gabung).mp4")
        guard mergedName == "\(base) (gabung).mp4" else { return }
        guard let partner = items.first(where: {
            $0.state == .completed && $0.id != done.id &&
            ($0.fileName as NSString).deletingPathExtension == base &&
            partnerExts.contains(($0.fileName as NSString).pathExtension.lowercased())
        }) else { return }
        let videoURL = downloadsDir.appendingPathComponent(isVideo ? done.fileName : partner.fileName)
        let audioURL = downloadsDir.appendingPathComponent(isVideo ? partner.fileName : done.fileName)
        guard fm.fileExists(atPath: videoURL.path), fm.fileExists(atPath: audioURL.path) else { return }
        let dest = downloadsDir.appendingPathComponent(mergedName)
        MJRLog("[YT] gabung otomatis mulai: \(base)")
        do {
            try await MediaMuxer.muxOrTranscode(videoFile: videoURL, audioFile: audioURL, outputFile: dest)
            registerCompletedFile(at: dest, sourceURL: done.url, fileName: mergedName)
            MJRLog("[YT] gabung otomatis selesai: \(mergedName)")
        } catch {
            MJRLog("[YT] gabung otomatis gagal: \(error.localizedDescription)")
        }
    }

    private func removeSegmentFiles(id: UUID) {
        let prefix = id.uuidString
        if let files = try? FileManager.default.contentsOfDirectory(at: segmentsDir, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasPrefix(prefix) { try? FileManager.default.removeItem(at: f) }
        }
    }

    // MARK: - Scheduler / timers
    func schedulerAllowsNow() -> Bool {
        guard settings.schedulerEnabled else { return true }
        let cal = Calendar.current
        let now = Date()
        let nowMin = cal.component(.hour, from: now) * 60 + cal.component(.minute, from: now)
        let start = settings.schedulerStartHour * 60 + settings.schedulerStartMinute
        let stop = settings.schedulerStopHour * 60 + settings.schedulerStopMinute
        if start == stop { return true }
        if start < stop { return nowMin >= start && nowMin < stop }
        return nowMin >= start || nowMin < stop // overnight window
    }

    private func startTimers() {
        schedulerTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                if self.settings.schedulerEnabled {
                    if !self.schedulerAllowsNow() { self.pauseAll() }
                    else if self.settings.queueEnabled {
                        for item in self.items where item.state == .queued { self.start(id: item.id) }
                    }
                }
            }
        }
        // Clipboard polling follows the switch live (audit m9): no
        // 3s timer running forever while monitoring is off. The sink
        // emits the current value immediately, so this also starts
        // the timer on launch when monitoring is on.
        $settings
            .map(\.clipboardMonitor)
            .removeDuplicates()
            .sink { [weak self] enabled in self?.setClipboardPolling(enabled) }
            .store(in: &cancellables)
    }

    private func setClipboardPolling(_ enabled: Bool) {
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        guard enabled else { return }
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.checkClipboard() }
        }
    }

    func checkClipboard() {
        guard settings.clipboardMonitor else { return }
        let currentCount = UIPasteboard.general.changeCount
        guard currentCount != lastClipboardChangeCount else { return }
        lastClipboardChangeCount = currentCount
        guard let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.hasPrefix("http"), URL(string: text) != nil,
              !items.contains(where: { $0.url == text }) else { return }
        lastClipboardURL = text
        guard !offeredClipboardURLs.contains(text) else { return }
        offeredClipboardURLs.insert(text)
        if pendingClipboardURL != text { pendingClipboardURL = text }
    }

    // MARK: - Notifications
    private func requestNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }
    func notify(title: String, body: String) {
        guard settings.notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    // MARK: - Files on disk
    func downloadedFiles() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: downloadsDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    }
    func deleteDownloadedFile(_ url: URL) { try? FileManager.default.removeItem(at: url) }
}
