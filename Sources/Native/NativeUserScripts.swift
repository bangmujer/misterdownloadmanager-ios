import CefSwiftUI
import Foundation

// Userscript untuk app Mac native (slice 3): mesin + UI impor.
// iOS menyuntik ~20 WKUserScript (DevTools bridge, forensik, deteksi
// login, timer bypass, dll — lihat BrowserSession.configureContent).
// Di native, yang dibawa:
//   1. Script import user: file *.user.js / *.js di folder dukungan
//      (~/Library/Application Support/MJR Browser/userscripts/) —
//      metadata Greasemonkey (// @match, // @exclude-match, // @run-at,
//      // @noframes) dibaca, script aktif disuntik ke setiap tab baru.
//   2. Lewati Timer bawaan: JS timer-bypass v1.0.75 yang sama seperti iOS
//      (disalin verbatim dari Sources/Userscripts/TimerBypassScript.swift
//      — sumber kebenaran tetap file itu; kalau JS-nya berubah di iOS,
//      salin ulang ke sini).
// Yang TIDAK dibawa (laporan, bukan setengah jalan): hook forensik +
// deteksi login (butuh port WebForensics/PasswordStore + UI-nya),
// script khusus iOS (bottom-bar lift, pinch-zoom), dan script khusus
// halaman (Terabox/Google AI Overview — butuh port JS-nya dari Browser.swift).
// PARITAS BUILTIN YANG DISENGAJA (audit v1.2.46 minor 14): dari lima
// builtin iOS (Hide cookie banners, Remove full-screen overlays,
// Gallery Unlock, Auto Normal, Hide Feed Ads), target native hanya
// punya timer bypass + Auto Normal sebagai literal. Tiga lainnya
// tidak di-port — userscript native hanya berasal dari file .js di
// folder pengguna. Kesenjangan ini disengaja, bukan kelalaian.
@MainActor
final class NativeUserScripts: ObservableObject {
    static let shared = NativeUserScripts()

    // MARK: - Model

    struct Entry: Identifiable, Codable {
        var id: String // nama file, unik di folder
        var name: String
        var enabled: Bool
        var matches: [String]
        var excludeMatches: [String]
        var injectionTime: InjectionTime
        var mainFrameOnly: Bool

        enum InjectionTime: String, Codable {
            case documentStart, documentEnd
        }
    }

    enum TimerBypassMode: String, CaseIterable {
        // Judul diselaraskan dengan TimerBypassMode iOS di
        // Sources/Browser/TimerBypassMenu.swift (audit v1.2.46):
        // kasus/raw value sama; kalau menambah kasus, ubah di
        // kedua tempat.
        case virtualClock, resolver, both
        var title: String {
            switch self {
            case .virtualClock: return "Jam Virtual 50x"
            case .resolver: return "Resolver Agresif"
            case .both: return "Keduanya"
            }
        }
    }

    static var scriptsDirectory: URL {
        NativeDownloadIntake.supportDir.appendingPathComponent("userscripts")
    }

    @Published private(set) var entries: [Entry] = []

    @Published var timerBypassEnabled: Bool {
        didSet { UserDefaults.standard.set(timerBypassEnabled, forKey: "NativeTimerBypassEnabled") }
    }
    @Published var timerBypassMode: TimerBypassMode {
        didSet { UserDefaults.standard.set(timerBypassMode.rawValue, forKey: "NativeTimerBypassMode") }
    }
    @Published var timerBypassAutoGetLink: Bool {
        didSet { UserDefaults.standard.set(timerBypassAutoGetLink, forKey: "NativeTimerBypassAutoGetLink") }
    }
    @Published var autoNormalEnabled: Bool {
        didSet { UserDefaults.standard.set(autoNormalEnabled, forKey: "NativeAutoNormalEnabled") }
    }

    // Script yang sedang terpasang di tab-tab (id -> CefUserScript yang
    // persis sama) — supaya removeUserScript bisa melepasnya lagi.
    private var appliedScripts: [String: CefUserScript] = [:]

    private var manifestFile: URL {
        Self.scriptsDirectory.appendingPathComponent("userscripts.json")
    }

    init() {
        let defaults = UserDefaults.standard
        // Default ikut iOS (BrowserSettings.skipTimers = true,
        // timerBypassMode = .virtualClock, autoClickGetLink = false).
        timerBypassEnabled = defaults.object(forKey: "NativeTimerBypassEnabled") as? Bool ?? true
        timerBypassMode = TimerBypassMode(rawValue: defaults.string(forKey: "NativeTimerBypassMode") ?? "") ?? .virtualClock
        timerBypassAutoGetLink = defaults.bool(forKey: "NativeTimerBypassAutoGetLink")
        autoNormalEnabled = defaults.object(forKey: "NativeAutoNormalEnabled") as? Bool ?? true
        reload()
    }

    // MARK: - Muat dari folder

    func reload() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.scriptsDirectory, withIntermediateDirectories: true)
        var manifest: [String: Bool] = [:]
        if let data = try? Data(contentsOf: manifestFile),
           let decoded = try? JSONDecoder().decode([String: Bool].self, from: data) {
            manifest = decoded
        }
        var loaded: [Entry] = []
        let files = (try? fm.contentsOfDirectory(at: Self.scriptsDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "js" {
            let id = file.lastPathComponent
            guard let source = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let meta = Self.parseMetadata(source)
            loaded.append(Entry(
                id: id,
                name: meta.name ?? id,
                enabled: manifest[id] ?? true,
                matches: meta.matches,
                excludeMatches: meta.excludeMatches,
                injectionTime: meta.injectionTime,
                mainFrameOnly: meta.noFrames))
        }
        entries = loaded.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        saveManifest()
    }

    private func saveManifest() {
        let manifest = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.enabled) })
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: manifestFile, options: [.atomic])
    }

    func setEnabled(_ entry: Entry, enabled: Bool) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].enabled = enabled
        saveManifest()
    }

    func source(for entry: Entry) -> String? {
        try? String(contentsOf: Self.scriptsDirectory.appendingPathComponent(entry.id), encoding: .utf8)
    }

    // MARK: - Impor / hapus

    func importScript(from url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.scriptsDirectory, withIntermediateDirectories: true)
        let dest = Self.scriptsDirectory.appendingPathComponent(url.lastPathComponent)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.copyItem(at: url, to: dest)
        reload()
    }

    func deleteScript(_ entry: Entry) {
        try? FileManager.default.removeItem(at: Self.scriptsDirectory.appendingPathComponent(entry.id))
        reload()
    }

    // MARK: - Suntik ke tab

    /// Script untuk tab baru (dipasang di CefPage.Configuration saat tab
    /// dibuat — lihat NativeTabManager.makePageConfiguration).
    func scriptsForNewTab() -> [CefUserScript] {
        var out: [CefUserScript] = []
        for entry in entries where entry.enabled {
            guard let source = source(for: entry) else { continue }
            out.append(cefScript(for: entry, source: source))
        }
        if timerBypassEnabled {
            out.append(timerBypassScript())
        }
        if autoNormalEnabled {
            out.append(autoNormalScript())
        }
        return out
    }

    /// Terapkan perubahan (toggle/impor/hapus) ke tab yang sedang terbuka:
    /// lepas semua script lama, pasang yang baru. Berlaku untuk dokumen
    /// yang dimuat sesudahnya — tab yang sedang terbuka perlu dimuat
    /// ulang supaya script baru jalan (sama seperti WKUserScript di iOS).
    func applyToTabs(_ tabs: [NativeTab]) {
        var wanted: [String: CefUserScript] = [:]
        for entry in entries where entry.enabled {
            guard let source = source(for: entry) else { continue }
            wanted[entry.id] = cefScript(for: entry, source: source)
        }
        if timerBypassEnabled {
            wanted["__timerBypass"] = timerBypassScript()
        }
        if autoNormalEnabled {
            wanted["__autoNormal"] = autoNormalScript()
        }
        for tab in tabs {
            for (_, script) in appliedScripts { tab.page.removeUserScript(script) }
            for (_, script) in wanted { tab.page.addUserScript(script) }
        }
        appliedScripts = wanted
    }

    private func cefScript(for entry: Entry, source: String) -> CefUserScript {
        CefUserScript(
            source: source,
            matching: entry.matches,
            excluding: entry.excludeMatches,
            injectionTime: entry.injectionTime == .documentEnd ? .documentEnd : .documentStart,
            frames: entry.mainFrameOnly ? .mainFrame : .all)
    }

    private func timerBypassScript() -> CefUserScript {
        CefUserScript(
            source: Self.timerBypassSource(mode: timerBypassMode.rawValue, autoGetLink: timerBypassAutoGetLink),
            injectionTime: .documentStart,
            frames: .mainFrame)
    }

    // MARK: - Metadata Greasemonkey

    private struct Metadata {
        var name: String?
        var matches: [String] = []
        var excludeMatches: [String] = []
        var injectionTime: Entry.InjectionTime = .documentStart
        var noFrames = false
    }

    /// Baca blok `// ==UserScript== ... // ==/UserScript==`. Tanpa blok
    /// metadata: jalan di semua halaman, document-start, semua frame.
    private static func parseMetadata(_ source: String) -> Metadata {
        var meta = Metadata()
        var inBlock = false
        for line in source.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.contains("==UserScript==") { inBlock = true; continue }
            if inBlock && text.contains("==/UserScript==") { break }
            guard inBlock else { continue }
            if let value = value(after: "@name", in: text) { meta.name = value }
            else if let value = value(after: "@match", in: text) { meta.matches.append(value) }
            else if let value = value(after: "@exclude-match", in: text) { meta.excludeMatches.append(value) }
            else if let value = value(after: "@run-at", in: text) {
                if value == "document-end" || value == "document-idle" { meta.injectionTime = .documentEnd }
            } else if text.contains("@noframes") { meta.noFrames = true }
        }
        return meta
    }

    /// Nilai setelah kunci di baris bentuk `// @match <nilai>`.
    private static func value(after key: String, in line: String) -> String? {
        guard let range = line.range(of: key) else { return nil }
        let rest = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    // MARK: - Lewati Timer (salinan verbatim dari iOS)

    /// Timer bypass terpadu v1.0.75 — SALINAN VERBATIM dari
    /// Sources/Userscripts/TimerBypassScript.swift (iOS): jam virtual 50x
    /// + Timer Link Resolver. Jangan edit JS di bawah langsung — sumber
    /// kebenaran tetap file iOS itu (edit timer-resolver.js di sana, cek
    /// node, regenerate, lalu salin ulang ke sini). Satu-satunya yang
    /// diubah dari aslinya: signature (mode jadi String) dan dua
    /// interpolasi Swift.
    static func timerBypassSource(mode: String, autoGetLink: Bool) -> String {
        return #"""
        (function () {
          'use strict';
          if (window.__mjrTimerBypass) return;
          window.__mjrTimerBypass = true;
          var MDN_TIMER_MODE = '\#(mode)'; // 'virtualClock' | 'resolver' | 'both'
          // Default OFF (Ruslim klik Get Link sendiri di halaman web).
          var MDN_AUTO_GET_LINK = \#(autoGetLink); // true = auto-klik tombol Get Link (default false)
          var RESOLVER_ON = MDN_TIMER_MODE === 'resolver' || MDN_TIMER_MODE === 'both';
          var VIRTUAL_ON = MDN_TIMER_MODE === 'virtualClock' || MDN_TIMER_MODE === 'both';
          var SPEED = 50;
          var ARM_WINDOW = 30000;
          var SERVER_WAIT_CAP = 15000;
          var GET_LINK_WINDOW = 60000;
          var nativeSetTimeout = window.setTimeout.bind(window);
          var nativeSetInterval = window.setInterval.bind(window);
          var nativeDateNow = Date.now;
          var NativeDate = window.Date;
          var nativePerfNow = null;
          try { nativePerfNow = performance.now.bind(performance); } catch (e) {}
          var timeOriginMs = 0;
          try { timeOriginMs = nativeDateNow() - nativePerfNow(); } catch (e) {}
          var clockActive = false;
          var clockBase = 0;
          var virtualBase = 0;
          function virtualNow() {
            if (!clockActive) return nativeDateNow();
            return virtualBase + (nativeDateNow() - clockBase) * SPEED;
          }
          function activateClock() {
            if (!VIRTUAL_ON || clockActive) return;
            clockBase = nativeDateNow();
            virtualBase = clockBase;
            clockActive = true;
          }
          function deactivateClock() { clockActive = false; }
          try {
            var PatchedDate = function () {
              var args = Array.prototype.slice.call(arguments);
              if (!(this instanceof PatchedDate)) return new NativeDate(virtualNow()).toString();
              if (args.length === 0) return new NativeDate(virtualNow());
              var Bound = Function.prototype.bind.apply(NativeDate, [null].concat(args));
              return new Bound();
            };
            PatchedDate.prototype = NativeDate.prototype;
            PatchedDate.now = function () { return virtualNow(); };
            PatchedDate.parse = NativeDate.parse;
            PatchedDate.UTC = NativeDate.UTC;
            window.Date = PatchedDate;
          } catch (e) {}
          try {
            performance.now = function () {
              if (!clockActive || !nativePerfNow) return nativePerfNow();
              return virtualNow() - timeOriginMs;
            };
          } catch (e) {}
          var armedUntil = 0;
          function isArmed() { return !stoodDown && nativeDateNow() < armedUntil; }
          var episodeStart = 0;
          var stoodDown = false;
          var stoodDownAt = 0; // v1.0.71: kapan stand-down terjadi (untuk cooldown)
          var emptyScans = 0; // v1.0.71: scan kosong beruntun (episodeDone butuh 3x)
          // --- State episode + auto-klik Get Link (revisi 2026-12-02) ---
          // episodeActive: user sudah tap tombol download / countdown gated
          // terlihat di halaman ini. episodeDone: timer sudah selesai dilewati
          // (tidak ada lagi tombol download yang terkunci + countdown terlihat).
          // getLinkClicked: guard sekali-klik per episode. getLinkDeadline:
          // batas 60 detik setelah episode selesai untuk menemukan tombol Get Link.
          var initialTrigger = null;
          var initialTriggerText = ''; // v1.0.74: teks trigger saat di-tap
          var gatedEls = []; // v1.0.75: tombol yang sempat terkunci saat episode
          var triggerWasGated = false; // v1.0.75: trigger sempat terkunci saat episode
          var episodeActive = false;
          var episodeDone = false;
          var getLinkClicked = false;
          var getLinkDeadline = 0;
          var clickGraceUntil = 0; // v1.0.72: auto-klik baru boleh setelah waktu ini
          var autoClicking = false; // v1.0.74: klik programmatic auto-klik tidak re-arm
          function armEpisode(triggerEl) {
            armedUntil = nativeDateNow() + ARM_WINDOW;
            episodeStart = 0;
            stoodDown = false;
            stoodDownAt = 0;
            emptyScans = 0;
            episodeActive = true;
            episodeDone = false;
            getLinkClicked = false;
            getLinkDeadline = 0;
            clickGraceUntil = 0;
            initialTrigger = triggerEl || null;
            initialTriggerText = triggerEl ? String(triggerEl.innerText || triggerEl.value || '').trim() : '';
            gatedEls = [];
            triggerWasGated = false;
            activateClock();
          }
          function markEpisodeDone(now) {
            if (!episodeActive || episodeDone) return;
            episodeDone = true;
            getLinkDeadline = now + GET_LINK_WINDOW;
            clickGraceUntil = now + 1500; // v1.0.72: jeda sebelum auto-klik boleh
            deactivateClock();
          }
          function scaleDelay(d) {
            d = Number(d) || 0;
            if (d <= 0) return d;
            return Math.max(0, Math.floor(d / SPEED));
          }
          function resolverScale(d, isInterval) {
            d = Number(d) || 0;
            if (isInterval) return (d >= 400 && d <= 5000) ? 25 : d;
            return (d >= 800 && d <= 20000) ? 20 : d;
          }
          function wrap(native, isInterval) {
            return function (fn, delay) {
              if (window.__mjrTimerFrozen) return 0;
              var args = Array.prototype.slice.call(arguments, 2);
              var d = Number(delay) || 0;
              if (!isArmed()) { /* native */ }
              else if (RESOLVER_ON && !VIRTUAL_ON) { d = resolverScale(d, isInterval); }
              else { d = scaleDelay(d); }
              return native.apply(window, [fn, d].concat(args));
            };
          }
          var wrappedSetTimeout = null;
          var wrappedSetInterval = null;
          function installWraps() {
            wrappedSetTimeout = wrap(nativeSetTimeout, false);
            wrappedSetInterval = wrap(nativeSetInterval, true);
            window.setTimeout = wrappedSetTimeout;
            window.setInterval = wrappedSetInterval;
          }
          installWraps();
          // v1.0.71 — heal: kalau halaman mengembalikan timer/Date asli
          // (inject telat, navigasi lunak, atau situs restore native),
          // pasang lagi wrapper-nya. Dipanggil tiap scan (500 ms) — tanpa
          // reload halaman. Guard identitas mencegah double-wrap.
          function healWraps() {
            try {
              if (window.setTimeout !== wrappedSetTimeout || window.setInterval !== wrappedSetInterval) {
                if (window.setTimeout !== wrappedSetTimeout) nativeSetTimeout = window.setTimeout.bind(window);
                if (window.setInterval !== wrappedSetInterval) nativeSetInterval = window.setInterval.bind(window);
                installWraps();
              }
              if (typeof PatchedDate === 'function' && window.Date !== PatchedDate) window.Date = PatchedDate;
            } catch (e) {}
          }
          // GM_setClipboard sengaja NO-OP: tidak ada bridge clipboard (keputusan
          // Ruslim 2026-12-02 — tidak ada panel, tidak ada salin link). Shim ini
          // hanya supaya userscript/halaman lain yang memanggilnya tidak crash.
          if (typeof window.GM_setClipboard !== 'function') {
            window.GM_setClipboard = function () {};
          }
          var DOWNLOAD_RE = /(download|unduh|get\s*link|continue|lanjutkan|free\s*download|go\s*to\s*link|go\s*to\s*download)/i;
          var COUNT_RE = /(\d+)\s*(seconds?|secs?|detik)/i;
          var WAIT_RE = /please\s*wait|mohon\s*tunggu|waiting|preparing/i;
          // Teks tombol Get Link (dan sejenisnya). DOWNLOAD_NOW tidak masuk ke
          // sini dengan sengaja: tombol awal "Download Now" bukan target klik.
          // v1.0.73: + "Go to Link" (freesupportfiles) dan varian lain.
          var GET_LINK_RE = /get\s*link|get\s*download|download\s*link|generate\s*link|create\s*link|ambil\s*link|dapatkan\s*link|tampilkan\s*link|go\s*to\s*link|go\s*to\s*download|visit\s*link|open\s*link|continue\s*to|get\s*file|download\s*file|buka\s*link/i;
          function isHidden(el) {
            var s = window.getComputedStyle(el);
            return s.display === 'none' || s.visibility === 'hidden';
          }
          function isClickableVisible(el) {
            if (!el || el.disabled) return false;
            if (el.getAttribute('aria-disabled') === 'true') return false;
            if (el.classList.contains('disabled')) return false;
            if (isHidden(el)) return false;
            try {
              if (parseFloat(window.getComputedStyle(el).opacity) === 0) return false;
              var r = el.getBoundingClientRect();
              if (!r || r.width <= 0 || r.height <= 0) return false;
            } catch (e) { return false; }
            // Bukan di dalam iframe iklan / slot iklan.
            try {
              if (el.closest('iframe')) return false;
              if (el.closest('[class*="adsbygoogle" i], [id*="adsbygoogle" i]')) return false;
            } catch (e) {}
            return true;
          }
          function findGetLinkButton() {
            var best = null;
            var bestScore = 0;
            var els = document.querySelectorAll('a, button, input[type="button"], input[type="submit"], [role="button"]');
            for (var i = 0; i < els.length; i++) {
              var el = els[i];
              var text = (el.innerText || el.value || el.getAttribute('aria-label') || '').trim();
              if (!GET_LINK_RE.test(text)) continue;
              // v1.0.74: initialTrigger hanya dilewati kalau teksnya MASIH
              // SAMA seperti saat di-tap. Kalau teksnya sudah berubah (satu
              // elemen yang sama berubah wujud jadi tombol Get Link, seperti
              // di freesupportfiles), dia target yang sah.
              // v1.0.75: juga boleh kalau trigger sempat terkunci saat episode
              // (tombol sama, teks tetap "Download", tapi sempat disabled).
              if (el === initialTrigger && text === initialTriggerText && !triggerWasGated) continue;
              if (!isClickableVisible(el)) continue;
              var score = 1;
              var idCls = ((el.id || '') + ' ' + (el.className && el.className.baseVal !== undefined ? el.className.baseVal : (el.className || ''))).toLowerCase();
              if (idCls.indexOf('golink') !== -1 || idCls.indexOf('get-link') !== -1 || idCls.indexOf('getlink') !== -1 || idCls.indexOf('gotolink') !== -1 || idCls.indexOf('go-to-link') !== -1) score += 3;
              if (/^\s*[✓✔]?\s*(get\s*link|go\s*to\s*link)\s*$/i.test(text)) score += 1;
              var href = '';
              try { href = el.getAttribute('href') || ''; } catch (e) {}
              if (href && href.indexOf('javascript:') !== 0 && href !== '#') score += 1;
              if (score > bestScore) { bestScore = score; best = el; }
            }
            if (best) return best;
            // v1.0.75 — fallback semua-situs: tombol download biasa yang sempat
            // terkunci saat episode lalu sudah terbuka (mis. tombol "Download"
            // yang tadinya disabled + countdown terpisah, atau "Continue").
            // Hanya kandidat yang tercatat di gatedEls, dan hanya kalau tidak
            // ada tombol Get Link.
            for (var j = 0; j < els.length; j++) {
              var el2 = els[j];
              if (gatedEls.indexOf(el2) === -1) continue;
              try { if (!document.documentElement.contains(el2)) continue; } catch (e) {}
              var text2 = (el2.innerText || el2.value || el2.getAttribute('aria-label') || '').trim();
              if (!DOWNLOAD_RE.test(text2)) continue;
              if (!isClickableVisible(el2)) continue;
              var score2 = 1;
              var idCls2 = ((el2.id || '') + ' ' + (el2.className && el2.className.baseVal !== undefined ? el2.className.baseVal : (el2.className || ''))).toLowerCase();
              if (idCls2.indexOf('download') !== -1) score2 += 1;
              if (score2 > bestScore) { bestScore = score2; best = el2; }
            }
            return best;
          }
          // Klik otomatis tombol Get Link — HANYA kalau toggle auto-klik
          // dihidupkan (default OFF: Ruslim mengetuknya sendiri). Sekali saja
          // per episode, hanya setelah episode timer selesai, dan hanya dalam
          // jendela 60 detik. Berhenti diam-diam kalau tombol tidak muncul.
          // (el.click()), tanpa preventDefault: handler halaman + no-redirect
          // MJR Browser tetap jalan seperti kalau user mengetuknya sendiri.
          // v1.0.72: jangan auto-klik selama teks countdown masih terlihat di
          // halaman — klik prematur saat timer masih jalan bisa me-restart /
          // memindah alur halaman, dan countdown setelahnya jalan normal
          // karena jam virtual sudah dimatikan. Gagal aman: user ketuk manual.
          // Countdown TERLINGKUP (audit v1.2.46 M6, cermin dari
          // TimerBypassScript iOS): hanya teks di dalam elemen widget
          // timer/countdown — BUKAN innerText seluruh body.
          var TIMER_WIDGET_SELECTORS = '[id*="timer" i], [class*="timer" i], [id*="countdown" i], [class*="countdown" i], [id*="golink" i], [class*="golink" i], [id*="go-link" i], [class*="go-link" i]';
          function hasScopedCountdownText() {
            try {
              var widgets = document.querySelectorAll(TIMER_WIDGET_SELECTORS);
              for (var i = 0; i < widgets.length; i++) {
                var t = widgets[i].innerText || widgets[i].textContent || '';
                if (COUNT_RE.test(t) || WAIT_RE.test(t)) return true;
              }
              return false;
            } catch (e) { return false; }
          }
          function tryClickGetLink(now) {
            if (!MDN_AUTO_GET_LINK) return false;
            if (!episodeDone || getLinkClicked) return false;
            if (now > getLinkDeadline) { episodeActive = false; return false; }
            // v1.0.72: jeda 1,5 detik setelah episodeDone + pastikan tidak ada
            // teks countdown yang tersisa — cegah klik prematur saat timer
            // sebenarnya masih jalan (kasus auto-klik ON di v1.0.70).
            if (now < clickGraceUntil) return false;
            var btn = findGetLinkButton();
            if (!btn) return false;
            if (hasScopedCountdownText()) return false;
            try {
              autoClicking = true; // v1.0.74: klik ini tidak boleh re-arm episode
              btn.click();
              autoClicking = false;
              getLinkClicked = true;
              episodeActive = false;
              return true;
            } catch (e) { autoClicking = false; return false; }
          }
          function enable(el) {
            try {
              el.removeAttribute('disabled');
              el.removeAttribute('aria-disabled');
              el.classList.remove('disabled');
              el.style.pointerEvents = 'auto';
              el.style.opacity = '';
              if (isHidden(el)) el.style.setProperty('display', 'inline-block', 'important');
            } catch (e) {}
          }
          function nearbyText(el) {
            var text = '';
            var node = el;
            for (var level = 0; level < 2 && node; level++) {
              node = node.parentElement;
              if (!node) break;
              text += ' ' + (node.innerText || '');
            }
            return text;
          }
          document.addEventListener('click', function (ev) {
            if (window.__mjrTimerFrozen) return;
            if (autoClicking) return; // v1.0.74: klik auto-klik bukan tap user
            var t = ev.target;
            var el = t && t.closest ? t.closest('a[href], button, [role="button"]') : null;
            if (!el) return;
            var text = el.innerText || el.value || '';
            var href = '';
            try { href = el.getAttribute('href') || ''; } catch (e) {}
            // Pasif: tidak preventDefault / stopPropagation — handler halaman
            // (termasuk no-redirect) tetap jalan. Pelajaran v1.0.64: href
            // javascript: tidak pernah diambil alih.
            if (DOWNLOAD_RE.test(text) || href.trim().indexOf('javascript:') === 0) {
              armEpisode(el);
            }
          }, true);
          function unlockHiddenUI() {
            if (!RESOLVER_ON || !isArmed()) return;
            var selectors = ['[id*="timer" i]', '[class*="timer" i]', '[id*="countdown" i]', '[class*="countdown" i]', '[id*="golink" i]', '[class*="golink" i]', '[id*="go-link" i]', '[class*="go-link" i]', '[id*="download" i]', '[class*="download" i]', '#sfTimerWidget', '#fsTimerWidget', '#golink', '#unduh'];
            document.querySelectorAll(selectors.join(',')).forEach(function (el) {
              var cs = window.getComputedStyle(el);
              if (cs.display === 'none' || cs.visibility === 'hidden' || parseFloat(cs.opacity) === 0) {
                el.style.setProperty('display', el.tagName === 'A' || el.tagName === 'BUTTON' ? 'inline-flex' : 'block', 'important');
                el.style.setProperty('visibility', 'visible', 'important');
                el.style.setProperty('opacity', '1', 'important');
              }
              if (el instanceof HTMLAnchorElement || el instanceof HTMLButtonElement) {
                el.removeAttribute('disabled');
                el.classList.remove('disabled', 'hidden', 'd-none');
              }
              if (el.children.length === 0 && el.textContent && /^\d{1,3}\s*(s|sec|seconds?|detik)?$/i.test(el.textContent.trim())) el.textContent = '0';
            });
          }
          // Poll berkala: buka UI yang terkunci + coba klik Get Link kalau
          // episodenya sudah selesai. Memakai native interval (tidak ikut ter-scale).
          function pollGetLink() {
            if (!RESOLVER_ON && !episodeDone) return;
            unlockHiddenUI();
            if (episodeDone) tryClickGetLink(nativeDateNow());
          }
          function scan() {
            if (window.__mjrTimerFrozen) { deactivateClock(); return; }
            try {
              if (!document.body) return;
              healWraps(); // v1.0.71: pulihkan wrapper kalau halaman restore native
              var now = nativeDateNow();
              // v1.0.71: stand-down tidak mengunci selamanya. Setelah cooldown
              // 10 detik, scan boleh re-arm — timer tahap kedua / situs yang
              // sempat dikira server-enforced bisa jalan lagi tanpa reload.
              if (stoodDown && now - stoodDownAt > 10000) {
                stoodDown = false;
                stoodDownAt = 0;
                episodeStart = 0;
              }
              var gatedSeen = false;
              // v1.0.75 dipersempit (audit M6, cermin iOS): countdown
              // di widget timer terpisah masih cukup, tapi harus
              // berasal dari widget/tombolnya — bukan dari teks
              // sembarang di badan halaman.
              var scopedCountdown = hasScopedCountdownText();
              // v1.0.75: catat kalau trigger sempat terkunci saat episode
              // (tombol yang sama berubah wujud tapi teksnya tetap "Download").
              if (initialTrigger) {
                try {
                  if (initialTrigger.disabled || initialTrigger.getAttribute('aria-disabled') === 'true' || initialTrigger.classList.contains('disabled') || isHidden(initialTrigger)) triggerWasGated = true;
                } catch (e) {}
              }
              var els = document.querySelectorAll('a, button, input[type="button"], input[type="submit"]');
              for (var i = 0; i < els.length; i++) {
                var el = els[i];
                var text = (el.innerText || el.value || el.getAttribute('aria-label') || '');
                if (!DOWNLOAD_RE.test(text)) continue;
                var gated = el.disabled || el.getAttribute('aria-disabled') === 'true' || el.classList.contains('disabled') || isHidden(el);
                if (!gated) continue;
                var near = nearbyText(el);
                if (!(COUNT_RE.test(text) || COUNT_RE.test(near) || WAIT_RE.test(near) || scopedCountdown)) continue;
                gatedSeen = true;
                if (stoodDown) continue;
                if (!episodeStart) episodeStart = now;
                if (!episodeActive) {
                  episodeActive = true;
                  episodeDone = false;
                  getLinkClicked = false;
                  initialTrigger = null;
                  gatedEls = [];
                  triggerWasGated = false;
                }
                // v1.0.75: catat tombol yang sempat terkunci (untuk fallback
                // auto-klik kalau tombol itu terbuka setelah countdown).
                if (gatedEls.indexOf(el) === -1) gatedEls.push(el);
                armedUntil = now + ARM_WINDOW;
                activateClock();
                // v1.0.72: selama tombol gated masih terlihat, geser terus
                // jeda auto-klik — klik hanya boleh 1,5 detik setelah tombol
                // gated terakhir terlihat.
                if (episodeDone) clickGraceUntil = now + 1500;
                if (now - episodeStart > SERVER_WAIT_CAP) {
                  stoodDown = true;
                  stoodDownAt = now; // v1.0.71: catat waktu stand-down (cooldown)
                  episodeStart = 0;
                  deactivateClock();
                  // Server-enforced: timer tidak akan habis sendiri, tapi kalau
                  // tombol Get Link muncul juga, Ruslim mengetuknya sendiri
                  // (atau auto-klik kalau toggle dihidupkan).
                  markEpisodeDone(now);
                  continue;
                }
                enable(el);
              }
              if (!gatedSeen) {
                episodeStart = 0;
                emptyScans++;
                if (clockActive && now >= armedUntil) deactivateClock();
                // v1.0.71: episodeDone baru setelah 3x scan kosong beruntun
                // (~1,5 detik) — re-render DOM sesaat antar tahap countdown
                // tidak lagi mematikan jam virtual.
                if (episodeActive && !episodeDone && emptyScans >= 3) markEpisodeDone(now);
              } else {
                emptyScans = 0;
              }
              if (episodeDone) tryClickGetLink(now);
            } catch (e) {}
          }
          nativeSetInterval(scan, 500);
          nativeSetInterval(pollGetLink, 900);
          var observer = new MutationObserver(function () {
            unlockHiddenUI();
            if (episodeDone) tryClickGetLink(nativeDateNow());
          });
          var startObserver = function () {
            pollGetLink();
            observer.observe(document.documentElement, {
              childList: true, subtree: true, attributes: true,
              attributeFilter: ['href', 'onclick', 'style', 'class', 'disabled', 'data-url', 'data-href', 'data-link', 'data-download']
            });
          };
          if (document.body) startObserver();
          else document.addEventListener('DOMContentLoaded', startObserver);
          if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', scan);
          else scan();
        })();
        """#
    }

    // MARK: - Auto Normal Inspeksi (salinan verbatim dari iOS)

    /// Otomatisasi form inspeksi E&I (Auto Normal v8) - SALINAN VERBATIM
    /// dari Sources/Userscripts/AutoNormalScript.swift (iOS): memilih opsi
    /// Normal, mengisi angka rutin, dan menampilkan pilihan 24/25 untuk
    /// suhu ruangan, serta rasio unbalance arus di item tiga fasa. Jangan edit JS di bawah langsung - sumber kebenaran
    /// tetap file iOS itu (dan berkas .js-nya); kalau berubah, salin ulang
    /// ke sini. Pembatasan host tidak ada di JS-nya: dipegang oleh
    /// `matching` di autoNormalScript(), sama seperti @match di header.
    static func autoNormalSource() -> String {
        return #"""
        // ==UserScript==
        // @name         Auto Normal Otomatis - E&I v13
        // @namespace    https://mjr-dev.my.id
        // @author       mjr-dev
        // @version      13.0
        // @description  Otomatis memilih opsi Normal (正常Normal) dan mengisi angka rutin di form inspeksi: lampu rusak 0, frekuensi incoming 50, suhu terminal kabel 27, suhu terminal kabel PLC 27. Untuk suhu ruangan dan jumlah filter kapasitor yang aktif, script menampilkan pilihan di dalam kartu (24/25, dan 0-8) dan pengguna yang memilih. KHUSUS item arus: kalau ketiga kolom arus fasa (A/B/C) sudah terisi, script langsung menampilkan hasil rasio unbalance (Max - Min) / Total — maks, min, rata-rata, substitusi angka, persen, dan hasil desimalnya — di dalam kartu. Hanya mengisi kolom yang masih kosong, hanya item yang memang ada di ruangan itu (menyesuaikan otomatis), dan tidak pernah mengklik ulang opsi yang sudah terpilih — jadi tidak mengganggu pengambilan foto dari galeri. Tombol "Baca meter" (v9) di item arus/tegangan tiga fasa membaca display meter dan mengisi ketiga kolom fasa setelah konfirmasi; AVG hanya dipakai untuk pencocokan, tidak pernah diisi. (v10) Kalau kartu sudah punya foto Site Photo yang diunggah, foto itu yang dibaca langsung tanpa memotret ulang; pengisian memakai native setter + verifikasi baca-balik supaya nilainya benar-benar menempel di kolom. (v11) "Baca meter" memakai file asli yang disimpan Gallery Unlock sebelum kompresi upload, supaya pembaca meter mendapat piksel asli tanpa kompresi ganda. (v12) Simpanan file asli dilepas otomatis begitu alur baca meter selesai (isi ke form atau batal), supaya tidak menahan memori halaman. (v13) Input file halaman ini berada di luar kartu (satu input bersama #cameraInput), jadi simpanan file asli dicari juga di seluruh dokumen — tapi hanya dipakai kalau kartu yang dibaca punya pratinjau Site Photo; pembersihan simpanan juga menjangkau input di luar kartu, supaya foto lama tidak terbaca ulang.
        // @match        *://10.128.4.218/*
        // @match        http://10.128.4.218:5000/inspection/*
        // @noframes
        // @grant        none
        // @run-at       document-end
        // ==/UserScript==
        
        (function () {
            'use strict';
        
            // Cegah pasang ganda kalau mesin mengevaluasi script dua kali di dokumen yang sama.
            if (window.__autoNormalV13) return;
            window.__autoNormalV13 = true;
        
            function norm(s) {
                return (s || '').replace(/\s+/g, '').toLowerCase();
            }
        
            // ------------------------------------------------------------------
            // Bagian 1: opsi Normal (dari v3/v4/v5, tidak berubah perilakunya)
            // ------------------------------------------------------------------
        
            // Jeda pendinginan per opsi: halaman menyimpan draft + me-render ulang
            // secara async setelah satu klik. Selama jeda ini opsi yang sama tidak
            // diklik lagi, supaya tidak ada render ulang liar di tengah proses lain
            // (mis. pengambilan foto). Setelah render ulang mendarat, tombol yang
            // terpilih dikenali lewat class "selected" dan tidak pernah diklik lagi.
            var COOL_MS = 2500;
            var cooling = new Map(); // kunci stabil "itemId:optionId" -> waktu klik terakhir
        
            function isNormalLabel(el) {
                var t = norm(el.textContent);
                return t === 'normal' || t === '正常' || t === '正常normal';
            }
        
            function isVisible(el) {
                try {
                    var cs = window.getComputedStyle(el);
                    if (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0') return false;
                    var r = el.getBoundingClientRect();
                    return r.width > 0 && r.height > 0;
                } catch (e) { return false; }
            }
        
            function isSelected(button) {
                // Template halaman: tombol terpilih membawa class "selected normal"
                // atau "selected abnormal". Cek atribut ARIA juga untuk jaga-jaga.
                if (button.classList && button.classList.contains('selected')) return true;
                if (button.getAttribute) {
                    if (button.getAttribute('aria-checked') === 'true') return true;
                    if (button.getAttribute('aria-pressed') === 'true') return true;
                }
                return false;
            }
        
            function itemKey(button) {
                var card = button.closest ? button.closest('[data-item]') : null;
                var itemId = card && card.dataset ? card.dataset.item : '';
                var optId = button.dataset ? button.dataset.option : '';
                return itemId + ':' + optId;
            }
        
            function tryClick(button) {
                if (!button || button.disabled) return;
                if (typeof button.isConnected === 'boolean' && !button.isConnected) return;
                if (!isNormalLabel(button)) return;
                if (isSelected(button)) return;
                if (!isVisible(button)) return;
                var key = itemKey(button);
                var now = Date.now();
                var last = cooling.get(key);
                if (last && now - last < COOL_MS) return;
                cooling.set(key, now);
                // SATU klik asli saja. Badai event sintetis (pointerdown/mousedown/
                // mouseup + click kiriman) di v2 memicu handler halaman dua kali.
                try { button.click(); } catch (e) {}
            }
        
            // ------------------------------------------------------------------
            // Bagian 2: isi angka rutin + pilihan (baru di v4; pilihan suhu di v5,
            // pilihan jumlah filter kapasitor di v6)
            // ------------------------------------------------------------------
            //
            // Pencocokan berdasarkan JUDUL item + LABEL kolom, bukan nomor urut —
            // jadi tiap ruangan yang itemnya beda-beda tetap terisi yang memang ada,
            // dan yang tidak ada dilewati begitu saja. Judul dinormalisasi
            // (huruf kecil, tanpa spasi) supaya cocok untuk judul Mandarin,
            // Indonesia, maupun gabungan keduanya.
            //
            // titleGroups: daftar grup kunci; satu grup cocok kalau SEMUA kunci
            // dalam grup itu ada di judul. fieldKeys: kunci label kolom.
            // choices: kalau ada, nilainya TIDAK diisi otomatis — script menampilkan
            // tombol pilihan di dalam kartu dan pengguna yang memilih. choiceLabel /
            // choiceSuffix: teks label dan akhiran tombol pilihannya.
            var FILL_RULES = [
                // Catat suhu ruangan -> pengguna memilih 24 atau 25
                { choices: ['24', '25'], choiceLabel: 'Suhu ruangan:', choiceSuffix: '°C', titleGroups: [['室内温度'], ['suhuruangan']], fieldKeys: ['读数'] },
                // Capacitor Cabinet, jumlah filter kapasitor yang aktif -> pengguna
                // memilih 0-8. Kunci judul HANYA bentuk "kabinet" (电容柜 /
                // capacitorcabinet) — item "Kondisi visual kapasitor" (电容器外观)
                // tidak cocok karena 器 != 柜 dan tidak mengandung "capacitorcabinet".
                // Kolom faktor daya (功率因数/faktor daya) sengaja TIDAK punya kunci,
                // jadi tidak pernah disentuh.
                { choices: ['0', '1', '2', '3', '4', '5', '6', '7', '8'], choiceLabel: 'Filter kapasitor aktif:', choiceSuffix: '', titleGroups: [['电容柜'], ['capacitorcabinet']], fieldKeys: ['电容投用个数', 'jumlahfilterkapasitor', 'filterkapasitor'] },
                // Lampu (jumlah lampu rusak) -> 0
                { value: '0', titleGroups: [['照明lampu'], ['lampu']], fieldKeys: ['损坏个数'] },
                // Frekuensi pada panel incoming -> 50 Hz
                { value: '50', titleGroups: [['进线柜频率'], ['frekuensipadapanelincoming']], fieldKeys: ['频率', 'frekuensi'] },
                // Suhu terminal sambungan kabel -> 27 °C
                { value: '27', titleGroups: [['电缆桩头温度'], ['suhuterminal', 'kabel']], fieldKeys: ['电缆桩头温度', 'terminal'] },
                // Terminasi kabel (varian kolom angka) -> 27; kalau itemnya bertipe
                // opsi, bagian 1 sudah memilihkan Normal.
                { value: '27', titleGroups: [['电缆头'], ['terminasikabel']], fieldKeys: ['电缆头', 'terminasi'] },
                // Terminal kabel PLC (suhu maksimum terukur, harus <60°C) -> 27 °C.
                // Judul "PLC接线端子 Terminal kabel PLC"; label kolomnya 读数.
                // Diletakkan terakhir supaya aturan yang lebih dulu (suhu terminal
                // sambungan kabel, terminasi kabel) tetap menang untuk judulnya.
                { value: '27', titleGroups: [['plc接线端子'], ['terminalkabelplc']], fieldKeys: ['读数'] }
            ];
        
            // Sekali diisi dalam satu sesi halaman, tidak diisi ulang — supaya kalau
            // pengguna menghapus/mengubah nilainya, script tidak melawannya.
            var filledKeys = new Set();
            // Kolom pilihan yang sudah ditutup tanpa memilih — tidak ditanya lagi sesi ini.
            var declinedKeys = new Set();
            var CHOOSER_CLASS = 'auto-normal-chooser';
        
            function matchRule(titleNorm) {
                for (var i = 0; i < FILL_RULES.length; i++) {
                    var rule = FILL_RULES[i];
                    for (var g = 0; g < rule.titleGroups.length; g++) {
                        var group = rule.titleGroups[g];
                        var ok = true;
                        for (var k = 0; k < group.length; k++) {
                            if (titleNorm.indexOf(group[k]) === -1) { ok = false; break; }
                        }
                        if (ok) return rule;
                    }
                }
                return null;
            }
        
            function fieldMatches(labelNorm, rule) {
                for (var j = 0; j < rule.fieldKeys.length; j++) {
                    if (labelNorm.indexOf(rule.fieldKeys[j]) !== -1) return true;
                }
                return false;
            }
        
            function cardTitle(card) {
                var h3 = card.querySelector ? card.querySelector('h3') : null;
                var text = h3 ? h3.textContent : (card.textContent || '').slice(0, 200);
                return norm(text);
            }
        
            function fillKey(input, card) {
                var itemId = card && card.dataset ? card.dataset.item : '';
                var fieldId = input.dataset ? input.dataset.numeric : '';
                return itemId + ':' + fieldId;
            }
        
            function tryFill(input, card, value) {
                if (!input || input.disabled || input.readOnly) return;
                if (typeof input.isConnected === 'boolean' && !input.isConnected) return;
                // Hanya kolom yang masih kosong. Nilai yang sudah ada (ketikan
                // pengguna / jawaban tersimpan) tidak pernah ditimpa.
                if (String(input.value || '').trim() !== '') return;
                var key = fillKey(input, card);
                if (filledKeys.has(key)) return;
                input.value = value;
                filledKeys.add(key);
                // Jalankan handler halaman persis seperti ketikan pengguna: 'input'
                // memperbarui model + menyimpan draft, 'change' menormalkan temuan.
                // Tidak ada .focus()/.blur() — supaya keyboard tidak tiba-tiba muncul
                // dan halaman tidak melompat.
                try { input.dispatchEvent(new Event('input', { bubbles: true })); } catch (e) {}
                try { input.dispatchEvent(new Event('change', { bubbles: true })); } catch (e) {}
            }
        
            function removeChooser(card) {
                if (!card || !card.querySelector) return;
                var row = card.querySelector('.' + CHOOSER_CLASS);
                if (row && row.parentNode) row.parentNode.removeChild(row);
            }
        
            function ensureChooser(card, input, rule) {
                var key = fillKey(input, card);
                if (filledKeys.has(key) || declinedKeys.has(key)) { removeChooser(card); return; }
                if (String(input.value || '').trim() !== '') { removeChooser(card); return; }
                if (card.querySelector('.' + CHOOSER_CLASS)) return;
        
                var row = document.createElement('div');
                row.className = CHOOSER_CLASS;
                row.setAttribute('data-chooser-for', key);
                // flex-wrap: pilihan 0-8 tidak muat sebaris di HP, biarkan mengalir
                // ke baris kedua di dalam kartu.
                row.style.cssText = 'display:flex;flex-wrap:wrap;gap:8px;align-items:center;margin:8px 0 2px;font-size:13px;';
                var label = document.createElement('span');
                label.textContent = rule.choiceLabel || 'Pilih:';
                label.style.cssText = 'color:#666;';
                row.appendChild(label);
        
                rule.choices.forEach(function (choice) {
                    var b = document.createElement('button');
                    b.type = 'button';
                    b.textContent = choice + (rule.choiceSuffix || '');
                    b.style.cssText = 'padding:6px 14px;border:1px solid #ccc;border-radius:8px;background:#fff;font-size:14px;cursor:pointer;';
                    b.addEventListener('click', function (ev) {
                        ev.preventDefault();
                        ev.stopPropagation();
                        tryFill(input, card, choice);
                        removeChooser(card);
                    });
                    row.appendChild(b);
                });
        
                var x = document.createElement('button');
                x.type = 'button';
                x.textContent = '✕';
                x.setAttribute('aria-label', 'Tutup pilihan');
                x.style.cssText = 'padding:6px 10px;border:1px solid #eee;border-radius:8px;background:transparent;font-size:13px;color:#999;cursor:pointer;';
                x.addEventListener('click', function (ev) {
                    ev.preventDefault();
                    ev.stopPropagation();
                    declinedKeys.add(key);
                    removeChooser(card);
                });
                row.appendChild(x);
        
                // Sisipkan tepat di bawah baris kolom angkanya, di dalam kartu —
                // jadi ikut tergulir bersama kartu dan tidak menutupi pil browser.
                var numericRow = input.closest ? input.closest('.numeric-row') : null;
                if (numericRow && numericRow.parentNode) {
                    numericRow.parentNode.insertBefore(row, numericRow.nextSibling);
                } else {
                    card.appendChild(row);
                }
            }
        
            function processCard(card) {
                var i;
                var btns = card.querySelectorAll('.option-button');
                for (i = 0; i < btns.length; i++) tryClick(btns[i]);
        
                // Kalau pengguna mengetik manual di kartu ini, pindai ulang supaya
                // baris pilihan yang sudah tidak relevan langsung hilang.
                if (card.dataset && !card.dataset.autoNormalBound) {
                    card.dataset.autoNormalBound = '1';
                    card.addEventListener('input', function () { processCard(card); }, true);
                }
        
                var rule = matchRule(cardTitle(card));
                // Panel rasio unbalance arus dihitung untuk SEMUA kartu (tidak
                // tergantung aturan isi angka) — di dalamnya sendiri yang
                // menentukan kartu ini item arus tiga fasa atau bukan.
                updateUnbalancePanel(card);
                ensureMeterButton(card);
                if (!rule) { removeChooser(card); return; }
        
                // Cari kolom angka target: label cocok dulu; kalau tidak ada yang
                // cocok dan kartu hanya punya satu kolom angka, pakai kolom itu.
                // PENGECUALIAN: aturan pilihan (choices) WAJIB cocok label — tanpa
                // itu, kartu Capacitor Cabinet yang hanya menampilkan kolom faktor
                // daya akan salah ditempeli pilihan 0-8.
                var target = null;
                var labelMatched = false;
                var rows = card.querySelectorAll('.numeric-row');
                for (i = 0; i < rows.length && !target; i++) {
                    var rowInput = rows[i].querySelector('input[data-numeric]');
                    if (!rowInput) continue;
                    var label = rows[i].querySelector('label');
                    var labelNorm = norm(label ? label.textContent : '');
                    if (fieldMatches(labelNorm, rule)) { target = rowInput; labelMatched = true; }
                }
                if (!target) {
                    var inputs = card.querySelectorAll('input[data-numeric]');
                    if (inputs.length === 1) target = inputs[0];
                }
                if (!target) { removeChooser(card); return; }
        
                if (rule.choices) {
                    if (!labelMatched) { removeChooser(card); return; }
                    ensureChooser(card, target, rule);
                } else {
                    removeChooser(card);
                    tryFill(target, card, rule.value);
                }
            }
        
            // ------------------------------------------------------------------
            // Bagian 3: rasio unbalance arus (baru di v8, KHUSUS item arus)
            // ------------------------------------------------------------------
            //
            // Kalau ketiga kolom arus fasa (A/B/C) sudah terisi angka, tampilkan
            // langsung di dalam kartu hasil perhitungannya: maks, min, rata-rata,
            // rumus (Max - Min) / Total + substitusi angkanya, rasio persen, dan
            // hasil desimalnya. Panel ini HANYA TAMPILAN — tidak pernah menulis
            // ke kolom form, jadi tidak mengganggu draft/penyimpanan halaman.
            // Item tegangan (电压 / Tegangan) sengaja TIDAK disentuh, begitu pula
            // item arus yang kolomnya bukan tiga fasa A/B/C.
            var UNBALANCE_CLASS = 'auto-normal-unbalance';
        
            function isCurrentTitle(titleNorm) {
                // Tegangan menang: judul yang menyebut tegangan/voltage tidak
                // pernah dianggap item arus, walau ada kata lain yang cocok.
                if (titleNorm.indexOf('电压') !== -1) return false;
                if (titleNorm.indexOf('tegangan') !== -1) return false;
                return titleNorm.indexOf('电流') !== -1 || titleNorm.indexOf('arus') !== -1;
            }
        
            function parseFieldNumber(input) {
                var s = String(input.value || '').trim().replace(',', '.');
                if (s === '') return null;
                var n = parseFloat(s);
                return isFinite(n) ? n : null;
            }
        
            function fmtShort(n) {
                // Tampilkan sependek mungkin: 288 (bukan 288.0), 12.5 tetap 12.5.
                var r = Math.round(n * 10000) / 10000;
                return String(r);
            }
        
            function currentInputs(card) {
                // Utamakan baris berlabel A/B/C; kalau labelnya tidak persis itu
                // (mis. "A相"), pakai ketiga kolom angka di kartu — asalkan
                // jumlahnya memang tepat tiga.
                var picked = [];
                var rows = card.querySelectorAll('.numeric-row');
                for (var i = 0; i < rows.length; i++) {
                    var label = rows[i].querySelector('label');
                    var t = norm(label ? label.textContent : '');
                    if (t === 'a' || t === 'b' || t === 'c') {
                        var rowInput = rows[i].querySelector('input[data-numeric]');
                        if (rowInput) picked.push(rowInput);
                    }
                }
                if (picked.length === 3) return picked;
                var inputs = card.querySelectorAll('input[data-numeric]');
                if (inputs.length === 3) return [inputs[0], inputs[1], inputs[2]];
                return null;
            }
        
            function removeUnbalancePanel(card) {
                if (!card || !card.querySelector) return;
                var p = card.querySelector('.' + UNBALANCE_CLASS);
                if (p && p.parentNode) p.parentNode.removeChild(p);
            }
        
            function updateUnbalancePanel(card) {
                if (!card || !card.querySelector) return;
                if (!isCurrentTitle(cardTitle(card))) { removeUnbalancePanel(card); return; }
                var inputs = currentInputs(card);
                if (!inputs) { removeUnbalancePanel(card); return; }
                var vals = [];
                for (var i = 0; i < 3; i++) {
                    var n = parseFieldNumber(inputs[i]);
                    if (n === null) { removeUnbalancePanel(card); return; }
                    vals.push(n);
                }
                var total = vals[0] + vals[1] + vals[2];
                if (!(total > 0)) { removeUnbalancePanel(card); return; }
                var max = Math.max(vals[0], vals[1], vals[2]);
                var min = Math.min(vals[0], vals[1], vals[2]);
                var avg = total / 3;
                var ratio = (max - min) / total;
                // Render ulang hanya kalau angkanya berubah — supaya mengetik di
                // kolom tidak membuat panel berkedip / dibangun ulang sia-sia.
                var sig = vals.join('|');
                var panel = card.querySelector('.' + UNBALANCE_CLASS);
                if (panel && panel.getAttribute('data-unbalance-sig') === sig) return;
                if (!panel) {
                    panel = document.createElement('div');
                    panel.className = UNBALANCE_CLASS;
                    // Sisipkan tepat di bawah baris kolom angka terakhir, di dalam
                    // kartu — jadi ikut tergulir bersama kartu dan tidak menutupi
                    // pil browser. Bukan position:fixed, bukan input: tidak
                    // mengganggu render ulang / pengambilan foto halaman.
                    var allRows = card.querySelectorAll('.numeric-row');
                    var lastRow = allRows.length ? allRows[allRows.length - 1] : null;
                    if (lastRow && lastRow.parentNode) {
                        lastRow.parentNode.insertBefore(panel, lastRow.nextSibling);
                    } else {
                        card.appendChild(panel);
                    }
                }
                panel.setAttribute('data-unbalance-sig', sig);
                panel.style.cssText = 'margin:8px 0 2px;padding:10px 12px;border:1px solid #e3e8ef;border-radius:10px;background:#f7f9fc;font-size:13px;line-height:1.5;color:#222;';
                var pct = (ratio * 100).toFixed(1) + '%';
                var dec = ratio.toFixed(3);
                panel.innerHTML =
                    '<div style="display:flex;justify-content:space-between;gap:8px;"><span>Arus maks (fasa)</span><b>' + fmtShort(max) + ' A</b></div>' +
                    '<div style="display:flex;justify-content:space-between;gap:8px;"><span>Arus min (fasa)</span><b>' + fmtShort(min) + ' A</b></div>' +
                    '<div style="display:flex;justify-content:space-between;gap:8px;"><span>Rata-rata</span><b>' + avg.toFixed(1) + ' A</b></div>' +
                    '<div style="display:flex;justify-content:space-between;gap:8px;margin-top:6px;padding-top:6px;border-top:1px solid #e3e8ef;"><span>Rumus</span><b>(Max - Min) / Total</b></div>' +
                    '<div style="display:flex;justify-content:space-between;gap:8px;"><span>Substitusi angka</span><b>(' + fmtShort(max) + ' - ' + fmtShort(min) + ') / ' + fmtShort(total) + '</b></div>' +
                    '<div style="display:flex;justify-content:space-between;align-items:center;gap:8px;margin-top:8px;padding:8px 10px;border-radius:8px;background:#eef6f0;"><span><b>Rasio Unbalance</b></span><span style="text-align:right;"><b style="font-size:20px;color:#16a34a;">' + pct + '</b><br><span style="font-size:12px;color:#666;">Desimal: ' + dec + '</span></span></div>';
            }
        
            // ------------------------------------------------------------------
            // Bagian 4: baca meter dari foto (baru di v9)
            // ------------------------------------------------------------------
            //
            // Tombol "Baca meter" di kartu item arus / tegangan tiga fasa.
            // Tombol hanya muncul kalau aplikasi menyediakan bridge native
            // mjrMeterOCR — di tempat lain script ini tidak berubah.
            // Ketukan pertama-tama mencari foto Site Photo yang sudah
            // diunggah di kartu ini dan mengirimkannya ke native untuk
            // dibaca langsung; kalau tidak ada foto, native yang memotret,
            // membaca display (Vision + cek AVG), dan meminta konfirmasi
            // sebelum MENGISI kolom lewat __mjrMeterFill. AVG tidak pernah
            // diisi: hanya dipakai native untuk pencocokan. Tombol
            // dinonaktifkan selama alur berjalan dan diaktifkan lagi lewat
            // __mjrMeterDone / __mjrMeterFill.
            var METER_CLASS = 'auto-normal-meter-btn';
        
            function isVoltageTitle(titleNorm) {
                return titleNorm.indexOf('电压') !== -1 || titleNorm.indexOf('tegangan') !== -1;
            }
        
            function isMeterTitle(titleNorm) {
                return isCurrentTitle(titleNorm) || isVoltageTitle(titleNorm);
            }
        
            function meterInputs(card) {
                // Aturan yang sama dengan panel unbalance: baris A/B/C
                // dulu, kalau tidak ada label itu, tepat tiga kolom angka.
                return currentInputs(card);
            }
        
            function cardTitleRaw(card) {
                var h3 = card.querySelector ? card.querySelector('h3') : null;
                var text = h3 ? h3.textContent : (card.textContent || '').slice(0, 200);
                return String(text || '').replace(/\s+/g, ' ').trim().slice(0, 120);
            }
        
            function meterCardKey(card) {
                var itemId = card && card.dataset ? (card.dataset.item || '') : '';
                var idx = -1;
                var all = document.querySelectorAll('.inspection-card');
                for (var i = 0; i < all.length; i++) {
                    if (all[i] === card) { idx = i; break; }
                }
                return { itemId: itemId, index: idx };
            }
        
            // Rujukan langsung ke kartu yang tombolnya diketuk (v10):
            // menghindar salah kartu kalau DOM me-render ulang atau ada
            // data-item duplikat antar-ruangan di antara ketuk dan isi.
            var __mjrMeterActiveCard = null;
            var __mjrMeterActiveKey = null;
        
            function resolveMeterCard(itemId, cardIndex) {
                try {
                    if (__mjrMeterActiveCard && document.contains(__mjrMeterActiveCard) &&
                        __mjrMeterActiveKey && __mjrMeterActiveKey.itemId === itemId &&
                        __mjrMeterActiveKey.index === cardIndex) {
                        return __mjrMeterActiveCard;
                    }
                } catch (e) {}
                return findMeterCard(itemId, cardIndex);
            }
        
            // Cari foto Site Photo yang sudah diunggah di kartu ini (v11):
            // berkas di input file, <img> pratinjau terbesar, atau elemen
            // dengan background-image. Kembalikan Promise yang resolve ke
            // data URL JPEG (maks 1600px) atau null. Kegagalan apa pun
            // berarti null, supaya alur jatuh kembali ke kamera.
            function canvasToPhotoDataURL(img, maxSide) {
                var w = img.naturalWidth || img.width;
                var h = img.naturalHeight || img.height;
                if (!w || !h) return null;
                var scale = Math.min(1, maxSide / Math.max(w, h));
                var c = document.createElement('canvas');
                c.width = Math.max(1, Math.round(w * scale));
                c.height = Math.max(1, Math.round(h * scale));
                var ctx = c.getContext('2d');
                if (!ctx) return null;
                try { ctx.drawImage(img, 0, 0, c.width, c.height); } catch (e) { return null; }
                try { return c.toDataURL('image/jpeg', 0.85); } catch (e) { return null; }
            }
        
            function loadImageElement(src) {
                return new Promise(function (resolve) {
                    var img = new Image();
                    img.onload = function () { resolve(img); };
                    img.onerror = function () { resolve(null); };
                    img.src = src;
                });
            }
        
            function urlToPhotoDataURL(url) {
                return fetch(url).then(function (resp) { return resp.blob(); }).then(function (blob) {
                    return new Promise(function (resolve) {
                        var reader = new FileReader();
                        reader.onload = function () {
                            loadImageElement(String(reader.result || '')).then(function (img) {
                                resolve(img ? canvasToPhotoDataURL(img, 1600) : null);
                            });
                        };
                        reader.onerror = function () { resolve(null); };
                        reader.readAsDataURL(blob);
                    });
                }).catch(function () { return null; });
            }
        
            // (v13) Pembantu cabang 1b: simpanan file asli dari input
            // sedokumen, dan pratinjau kartu sebagai bukti foto itu milik
            // kartu yang sedang dibaca.
            function readFileOriginalAsDataURL(file) {
                return new Promise(function (resolve) {
                    var reader = new FileReader();
                    reader.onload = function () { resolve(String(reader.result || '') || null); };
                    reader.onerror = function () { resolve(null); };
                    reader.readAsDataURL(file);
                });
            }
            function documentStashFile() {
                try {
                    var cam = document.getElementById('cameraInput');
                    if (cam && cam.__mjrOriginalFiles && cam.__mjrOriginalFiles.length) {
                        return cam.__mjrOriginalFiles[0];
                    }
                    var inputs = document.querySelectorAll('input[type="file"]');
                    for (var i = 0; i < inputs.length; i++) {
                        var originals = inputs[i].__mjrOriginalFiles;
                        if (originals && originals.length) return originals[0];
                    }
                } catch (e) {}
                return null;
            }
            function cardHasPreview(card) {
                try {
                    var imgs = card.querySelectorAll('img');
                    for (var j = 0; j < imgs.length; j++) {
                        var im = imgs[j];
                        var r = im.getBoundingClientRect ? im.getBoundingClientRect() : null;
                        var dw = r ? r.width : (im.width || 0);
                        var dh = r ? r.height : (im.height || 0);
                        if ((im.naturalWidth || 0) >= 80 && dw >= 40 && dh >= 40) return true;
                    }
                } catch (e) {}
                return false;
            }
        
            function findCardPhoto(card) {
                // 1) Berkas di input file kartu (foto yang baru diunggah).
                // (v11) Gallery Unlock menyimpan file ASLI di
                // __mjrOriginalFiles sebelum kompresi upload; kalau ada,
                // data URL file asli itu dikirim apa adanya (tanpa canvas
                // 1600px) supaya OCR membaca piksel asli. Tanpa simpanan
                // itu, jalur v10 di bawah tidak berubah.
                try {
                    var fileInputs = card.querySelectorAll('input[type="file"]');
                    for (var i = 0; i < fileInputs.length; i++) {
                        var inp = fileInputs[i];
                        var originals = inp.__mjrOriginalFiles;
                        var useOriginal = !!(originals && originals.length);
                        var file = useOriginal ? originals[0] : (inp.files && inp.files[0]);
                        if (file) {
                            return new Promise(function (resolve) {
                                var reader = new FileReader();
                                reader.onload = function () {
                                    var url = String(reader.result || '');
                                    if (useOriginal) { resolve(url || null); return; }
                                    if (url.indexOf('data:image/') === 0) {
                                        loadImageElement(url).then(function (img) {
                                            resolve(img ? (canvasToPhotoDataURL(img, 1600) || url) : url);
                                        });
                                        return;
                                    }
                                    resolve(url || null);
                                };
                                reader.onerror = function () { resolve(null); };
                                reader.readAsDataURL(file);
                            });
                        }
                    }
                    // 1b) (v13) Input file halaman ini berada di LUAR kartu
                    // (satu input bersama #cameraInput untuk semua kartu),
                    // jadi simpanan file asli tidak terlihat kalau hanya
                    // mencari di dalam kartu. Kalau kartu ini punya
                    // pratinjau Site Photo — bukti ada foto yang dipilih
                    // untuk kartu ini — pakai simpanan file asli dari input
                    // sedokumen, data URL apa adanya tanpa canvas.
                    var docFile = documentStashFile();
                    if (docFile && cardHasPreview(card)) {
                        return readFileOriginalAsDataURL(docFile);
                    }
                } catch (e) {}
                // 2) <img> pratinjau terbesar di kartu (thumbnail Site Photo).
                try {
                    var imgs = card.querySelectorAll('img');
                    var best = null, bestArea = 0;
                    for (var j = 0; j < imgs.length; j++) {
                        var im = imgs[j];
                        var r = im.getBoundingClientRect ? im.getBoundingClientRect() : null;
                        var dw = r ? r.width : (im.width || 0);
                        var dh = r ? r.height : (im.height || 0);
                        if ((im.naturalWidth || 0) < 80 || dw < 40 || dh < 40) continue;
                        var area = dw * dh;
                        if (area > bestArea) { bestArea = area; best = im; }
                    }
                    if (best) {
                        var src = best.currentSrc || best.src || '';
                        if (src.indexOf('data:image/') === 0) {
                            return loadImageElement(src).then(function (img) {
                                return img ? (canvasToPhotoDataURL(img, 1600) || src) : src;
                            });
                        }
                        if (src) return urlToPhotoDataURL(src);
                    }
                } catch (e) {}
                // 3) Elemen dengan background-image di kartu.
                try {
                    var all = card.querySelectorAll('*');
                    for (var k = 0; k < all.length; k++) {
                        var bg = '';
                        try { bg = window.getComputedStyle(all[k]).backgroundImage || ''; } catch (e2) {}
                        var m = /url\(["']?(.*?)["']?\)/.exec(bg);
                        if (m && m[1] && m[1].indexOf('data:') !== 0) return urlToPhotoDataURL(m[1]);
                    }
                } catch (e) {}
                return Promise.resolve(null);
            }
        
            function findMeterCard(itemId, cardIndex) {
                if (itemId) {
                    try {
                        var byId = document.querySelector('.inspection-card[data-item="' + itemId + '"]');
                        if (byId) return byId;
                    } catch (e) {}
                }
                var all = document.querySelectorAll('.inspection-card');
                if (cardIndex >= 0 && cardIndex < all.length) return all[cardIndex];
                return null;
            }
        
            function resetMeterButton(card) {
                if (!card || !card.querySelector) return;
                var b = card.querySelector('.' + METER_CLASS);
                if (!b) return;
                b.disabled = false;
                b.textContent = '📷 Baca meter';
            }
        
            function removeMeterButton(card) {
                if (!card || !card.querySelector) return;
                var b = card.querySelector('.' + METER_CLASS);
                if (b && b.parentNode) b.parentNode.removeChild(b);
            }
        
            function ensureMeterButton(card) {
                if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.mjrMeterOCR) return;
                if (!isMeterTitle(cardTitle(card))) { removeMeterButton(card); return; }
                if (!meterInputs(card)) { removeMeterButton(card); return; }
                if (card.querySelector('.' + METER_CLASS)) return;
                var b = document.createElement('button');
                b.type = 'button';
                b.className = METER_CLASS;
                b.textContent = '📷 Baca meter';
                b.style.cssText = 'display:block;margin:8px 0 2px;padding:7px 14px;border:1px solid #237BFA;border-radius:8px;background:#eef4ff;color:#237BFA;font-size:13px;cursor:pointer;';
                b.addEventListener('click', function (ev) {
                    ev.preventDefault();
                    ev.stopPropagation();
                    if (b.disabled) return;
                    b.disabled = true;
                    b.textContent = 'Membaca foto…';
                    var k = meterCardKey(card);
                    __mjrMeterActiveCard = card;
                    __mjrMeterActiveKey = k;
                    var payload = { itemId: k.itemId, cardIndex: k.index, title: cardTitleRaw(card) };
                    function postCapture() {
                        try {
                            payload.type = 'capture';
                            window.webkit.messageHandlers.mjrMeterOCR.postMessage(payload);
                        } catch (e) {
                            resetMeterButton(card);
                        }
                    }
                    // Foto Site Photo yang sudah diunggah dibaca langsung (v10);
                    // kalau tidak ada / gagal / kelamaan, jatuh ke kamera.
                    var raced = Promise.race([findCardPhoto(card), new Promise(function (res) {
                        setTimeout(function () { res(null); }, 8000);
                    })]);
                    raced.then(function (dataURL) {
                        if (dataURL) {
                            try {
                                payload.type = 'photo';
                                payload.image = dataURL;
                                window.webkit.messageHandlers.mjrMeterOCR.postMessage(payload);
                            } catch (e) { postCapture(); }
                        } else {
                            postCapture();
                        }
                    }).catch(function () { postCapture(); });
                });
                var allRows = card.querySelectorAll('.numeric-row');
                var lastRow = allRows.length ? allRows[allRows.length - 1] : null;
                if (lastRow && lastRow.parentNode) {
                    lastRow.parentNode.insertBefore(b, lastRow.nextSibling);
                } else {
                    card.appendChild(b);
                }
            }
        
            // Menulis satu kolom dengan cara yang dikenali framework halaman
            // (native setter + event input/change + blur) dan memverifikasi
            // baca-balik: input type=number menolak "88,52" (koma) sehingga
            // nilainya jadi kosong — dicoba lagi dengan pemisah sebaliknya.
            function setMeterFieldValue(input, raw) {
                var s = String(raw == null ? '' : raw);
                var dot = s.replace(',', '.');
                var comma = s.replace('.', ',');
                var tries = [s];
                if (tries.indexOf(dot) === -1) tries.push(dot);
                if (tries.indexOf(comma) === -1) tries.push(comma);
                var desc = null;
                try {
                    var proto = (window.HTMLInputElement && window.HTMLInputElement.prototype) || null;
                    desc = proto && Object.getOwnPropertyDescriptor(proto, 'value');
                } catch (e) {}
                for (var i = 0; i < tries.length; i++) {
                    try {
                        if (desc && desc.set) { desc.set.call(input, tries[i]); }
                        else { input.value = tries[i]; }
                    } catch (e) {
                        try { input.value = tries[i]; } catch (e2) {}
                    }
                    try { input.dispatchEvent(new Event('input', { bubbles: true })); } catch (e) {}
                    try { input.dispatchEvent(new Event('change', { bubbles: true })); } catch (e) {}
                    try { input.blur(); } catch (e) {}
                    var back = String(input.value == null ? '' : input.value).trim();
                    if (back !== '') {
                        var got = parseFloat(back.replace(',', '.'));
                        var want = parseFloat(dot);
                        if (isFinite(got) && isFinite(want) && Math.abs(got - want) < 0.005) return true;
                        if (!isFinite(want)) return true;
                    }
                }
                return String(input.value || '').trim() !== '';
            }
        
            // (v12) Lepas simpanan file asli Gallery Unlock begitu alur
            // baca meter selesai (isi/batal): file asli hanya perlu hidup
            // dari momen dipilih sampai dibaca. Yang dilepas hanya referensi
            // di memori halaman — berkas foto di galeri tidak disentuh, dan
            // upload yang sudah jalan memakai salinan terkompresinya sendiri.
            // (v13) Input bersama di luar kartu (#cameraInput) tidak
            // terjangkau lewat kartu; simpanannya harus dilepas juga,
            // kalau tidak foto lama masih menempel dan terbaca ulang di
            // kartu lain. Kartu boleh null (dipanggil saat batal): simpanan
            // sedokumen tetap dilepas.
            function clearMeterOriginalFiles(card) {
                try {
                    var lists = [];
                    if (card && card.querySelectorAll) {
                        lists.push(card.querySelectorAll('input[type="file"]'));
                    }
                    lists.push(document.querySelectorAll('input[type="file"]'));
                    for (var li = 0; li < lists.length; li++) {
                        var fileInputs = lists[li];
                        for (var i = 0; i < fileInputs.length; i++) {
                            try { fileInputs[i].__mjrOriginalFiles = null; } catch (eN) {}
                        }
                    }
                } catch (e) {}
            }
        
            // Dipanggil native SETELAH pengguna mengonfirmasi: mengisi
            // ketiga kolom fasa (nilai sudah dikonfirmasi, jadi kolom
            // yang sudah terisi pun ditimpa — hanya kartu ini saja),
            // lalu memicu processCard supaya panel unbalance ikut segar.
            window.__mjrMeterFill = function (itemId, cardIndex, values) {
                var card = resolveMeterCard(itemId, cardIndex);
                if (!card) return false;
                var inputs = meterInputs(card);
                if (!inputs || !values || values.length !== 3) { resetMeterButton(card); return false; }
                var filled = 0;
                for (var i = 0; i < 3; i++) {
                    var input = inputs[i];
                    if (!input || input.disabled || input.readOnly) continue;
                    if (setMeterFieldValue(input, values[i])) filled++;
                }
                resetMeterButton(card);
                __mjrMeterActiveCard = null;
                __mjrMeterActiveKey = null;
                clearMeterOriginalFiles(card);
                processCard(card);
                return filled > 0;
            };
        
            // Dipanggil native kalau alur dibatalkan: tombol aktif lagi.
            window.__mjrMeterDone = function (itemId, cardIndex) {
                var card = findMeterCard(itemId, cardIndex);
                clearMeterOriginalFiles(card);
                clearMeterOriginalFiles(__mjrMeterActiveCard);
                __mjrMeterActiveCard = null;
                __mjrMeterActiveKey = null;
                resetMeterButton(card);
            };
        
            // ------------------------------------------------------------------
            // Pemindaian: MutationObserver saja, tanpa sapu berkala
            // ------------------------------------------------------------------
        
            function scanNode(node) {
                if (!node || node.nodeType !== 1) return;
                var card = null;
                if (node.matches && node.matches('.inspection-card')) {
                    card = node;
                } else if (node.closest) {
                    card = node.closest('.inspection-card');
                }
                if (card) {
                    processCard(card);
                    return;
                }
                // Di luar kartu (seharusnya tidak ada, tapi untuk jaga-jaga):
                // tetap tangani tombol opsi yang terlihat.
                if (node.matches && node.matches('.option-button')) tryClick(node);
                if (node.querySelectorAll) {
                    var btns = node.querySelectorAll('.option-button');
                    for (var i = 0; i < btns.length; i++) tryClick(btns[i]);
                }
            }
        
            function scan(root) {
                if (!root) return;
                // Bersihkan entri pendinginan yang sudah kedaluwarsa, sesekali saja.
                if (cooling.size > 200) {
                    var now = Date.now();
                    cooling.forEach(function (ts, k) {
                        if (now - ts > COOL_MS * 4) cooling.delete(k);
                    });
                }
                if (root.nodeType === 1) {
                    scanNode(root);
                    if (root.querySelectorAll) {
                        var cards = root.querySelectorAll('.inspection-card');
                        for (var i = 0; i < cards.length; i++) processCard(cards[i]);
                    }
                } else if (root.querySelectorAll) {
                    var all = root.querySelectorAll('.inspection-card');
                    for (var j = 0; j < all.length; j++) processCard(all[j]);
                }
            }
        
            function start() {
                scan(document);
                if (window.MutationObserver && document.documentElement) {
                    var mo = new MutationObserver(function (mutations) {
                        for (var i = 0; i < mutations.length; i++) {
                            var m = mutations[i];
                            if (m.type === 'childList') {
                                for (var j = 0; j < m.addedNodes.length; j++) {
                                    var node = m.addedNodes[j];
                                    if (node.nodeType === 1) scanNode(node);
                                }
                            } else if (m.type === 'attributes' && m.target) {
                                scanNode(m.target);
                            } else if (m.type === 'characterData' && m.target && m.target.parentElement) {
                                scanNode(m.target.parentElement);
                            }
                        }
                    });
                    // Form Vue dirender belakangan (tap ruangan -> form), sering jauh
                    // setelah halaman dimuat — jadi awasi DOM terus. Tidak ada sapu
                    // berkala: pengamat ini sudah menangkap setiap render ulang.
                    mo.observe(document.documentElement, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ['class'] });
                }
            }
        
            if (document.readyState === 'loading') {
                document.addEventListener('DOMContentLoaded', start);
            } else {
                start();
            }
        
            // Indikator aktif
            window.addEventListener('DOMContentLoaded', function () {
                var badge = document.createElement('div');
                badge.textContent = 'Auto Normal v9 aktif';
                badge.style.cssText = 'position:fixed;bottom:8px;left:8px;background:rgba(52,199,89,0.9);color:#fff;font-size:10px;padding:3px 7px;border-radius:6px;z-index:999999;pointer-events:none;font-family:-apple-system,sans-serif;';
                document.body.appendChild(badge);
                setTimeout(function () { badge.remove(); }, 3000);
            });
        })();
        """#
    }

    private func autoNormalScript() -> CefUserScript {
        CefUserScript(
            source: Self.autoNormalSource(),
            matching: ["*://10.128.4.218/*"],
            injectionTime: .documentEnd,
            frames: .mainFrame)
    }
}
