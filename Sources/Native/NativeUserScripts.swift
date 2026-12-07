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
        case virtualClock, resolver, both
        var title: String {
            switch self {
            case .virtualClock: return "Jam virtual"
            case .resolver: return "Resolver"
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
          function hasCountdownText() {
            try {
              if (!document.body) return false;
              var t = document.body.innerText || '';
              return COUNT_RE.test(t) || WAIT_RE.test(t);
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
            if (hasCountdownText()) return false;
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
              // v1.0.75: teks countdown di mana pun di halaman sudah cukup —
              // countdown tidak harus menempel di tombol (pola situs lain).
              var pageCountdown = hasCountdownText();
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
                if (!(COUNT_RE.test(text) || COUNT_RE.test(near) || WAIT_RE.test(near) || pageCountdown)) continue;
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
}
