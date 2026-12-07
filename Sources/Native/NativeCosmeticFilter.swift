import CefSwiftUI
import Foundation

// Filter kosmetik native (lanjutan slice 3): aturan css-display-none
// Ghostery (WebKit content-blocker JSON, sama seperti AdBlock — 7 file
// ghostery-rules-N.json) disuntik ke tiap halaman sebagai stylesheet.
//
// Cara kerja:
//  1. Saat app start, 7 file JSON dibaca di background dan aturan
//     css-display-none dikompilasi: selector biasa dikelompokkan per
//     domain (if-domain) + satu gumpal generik (tanpa if-domain); selector
//     yang sudah berupa aturan CSS lengkap (`sel { decl; }`, 30 aturan di
//     set saat ini) disuntik verbatim, seperti yang dilakukan WebKit.
//  2. Satu CefUserScript per tab (document-start, main frame saja):
//     script JS mencari host halaman, mengambil selector yang relevan
//     (gumpal generik + bucket domain yang cocok, minus unless-domain),
//     lalu memasangnya sebagai CSSStyleSheet yang diadopsi dokumen +
//     shadow root (pola CefUserScript.styleSheet), dengan fallback
//     <style> kalau ada selector tidak valid di gumpalnya.
//  3. Tab yang sudah terbuka saat filter selesai dimuat ikut disuntik:
//     NativeTabManager.newTab mendaftarkan manager-nya ke filter ini.
//
// Scoping mengikuti semantik WebKit: if-domain `example.com` cocok untuk
// `example.com` dan subdomain-nya; unless-domain mengecualikan. Semua
// aturan di set Ghostery saat ini punya url-filter `.*` — aturan dengan
// url-filter lain dilewati (dihitung skipped) supaya tidak diterapkan ke
// halaman yang salah.
//
// Cakupan: 22.967 aturan kosmetik (13.638 generik + 9.329 per-domain,
// 7.258 domain) — semuanya ter-cover; 0 dilewati di set saat ini.
// Batasan jujur v1: hanya main frame (iframe tidak disuntik — slot iklan
// di iframe umumnya sudah gagal dimuat karena diblokir request filter);
// toggle on/off ada (UserDefaults) tapi belum ada tombol toolbar —
// tombol shield AdBlock saat ini hanya mengontrol request filter.
//
// @Observable (bukan ObservableObject): seperti NativeAdBlock.
@MainActor @Observable
final class NativeCosmeticFilter {
    static let shared = NativeCosmeticFilter()

    struct Stats {
        var rules: Int
        var generic: Int
        var domains: Int
        var skipped: Int
    }

    enum State {
        case idle
        case loading
        case ready(stats: Stats)
        case failed(String)
    }

    private(set) var state: State = .idle

    /// Default ikut AdBlock (nyala). Toggle belum ada di toolbar (v1) —
    /// nilai tersimpan di UserDefaults dan dipakai saat tab dibuat.
    var isEnabled: Bool = UserDefaults.standard.object(forKey: "NativeCosmeticEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "NativeCosmeticEnabled")
            applyToRegisteredTabs()
        }
    }

    private init() {}

    var statusText: String {
        switch state {
        case .idle: return "Filter kosmetik belum dimuat"
        case .loading: return "Memuat aturan kosmetik…"
        case .ready(let stats):
            return "Kosmetik: \(stats.rules) aturan, \(stats.domains) domain" + (stats.skipped > 0 ? " (\(stats.skipped) dilewati)" : "")
        case .failed(let message): return "Filter kosmetik gagal dimuat: \(message)"
        }
    }

    func toggle() {
        isEnabled.toggle()
    }

    /// Muat aturan di background (sekali saja). Dipanggil dari
    /// MJRNativeApp.init, berdampingan dengan NativeAdBlock.
    func startLoading() {
        guard case .idle = state else { return }
        state = .loading
        Task.detached(priority: .utility) {
            let result = Self.loadRulesFromBundle()
            await self.finishLoading(result)
        }
    }

    private func finishLoading(_ result: LoadResult) async {
        switch result {
        case .success(let source, let stats):
            cachedScript = CefUserScript(
                source: source,
                excluding: ["chrome://*", "chrome-extension://*"],
                injectionTime: .documentStart,
                frames: .mainFrame)
            state = .ready(stats: stats)
            applyToRegisteredTabs()
        case .failure(let message):
            state = .failed(message)
        }
    }

    // MARK: - Suntik ke tab

    /// Script untuk tab baru (dipasang di CefPage.Configuration saat tab
    /// dibuat — lihat NativeTabManager.makePageConfiguration). Kosong kalau
    /// filter belum siap / dimatikan.
    func scriptsForNewTab() -> [CefUserScript] {
        guard let script = cosmeticScript() else { return [] }
        // Catat sebagai script yang terpasang, supaya toggle off nanti
        // bisa melepasnya dari tab ini (applyToTabs melepas appliedScript).
        appliedScript = script
        return [script]
    }

    /// Terapkan perubahan (selesai dimuat / toggle) ke tab yang sedang
    /// terbuka: lepas script lama, pasang yang baru. Berlaku untuk dokumen
    /// yang dimuat sesudahnya — tab yang sedang terbuka perlu dimuat ulang
    /// supaya stylesheet baru jalan (sama seperti WKUserScript di iOS).
    func applyToTabs(_ tabs: [NativeTab]) {
        if let old = appliedScript {
            for tab in tabs { tab.page.removeUserScript(old) }
            appliedScript = nil
        }
        guard let script = cosmeticScript() else { return }
        for tab in tabs { tab.page.addUserScript(script) }
        appliedScript = script
    }

    private func cosmeticScript() -> CefUserScript? {
        guard isEnabled, case .ready = state else { return nil }
        return cachedScript
    }

    // MARK: - Registrasi manager (tab yang sudah terbuka)

    /// Kotak weak: manager disimpan lemah supaya filter (singleton) tidak
    /// menahan view/manager tetap hidup.
    private final class WeakManager {
        weak var value: NativeTabManager?
        init(_ value: NativeTabManager) { self.value = value }
    }

    private var managers: [WeakManager] = []
    private var cachedScript: CefUserScript?
    private var appliedScript: CefUserScript?

    /// Tab baru mendaftarkan manager-nya supaya filter yang selesai dimuat
    /// belakangan bisa menyuntik ke tab yang sudah terbuka (dipanggil dari
    /// NativeTabManager.newTab — satu baris, idempotent).
    func register(manager: NativeTabManager) {
        managers.removeAll { $0.value == nil }
        guard !managers.contains(where: { $0.value === manager }) else { return }
        managers.append(WeakManager(manager))
    }

    private func applyToRegisteredTabs() {
        managers.removeAll { $0.value == nil }
        for manager in managers.compactMap(\.value) {
            applyToTabs(manager.tabs)
        }
    }

    // MARK: - Muat aturan

    private enum LoadResult: Sendable {
        case success(source: String, stats: Stats)
        case failure(String)
    }

    /// Indeks aturan kosmetik yang sudah dikompilasi. sel = selector
    /// biasa; raw = sudah berupa aturan CSS lengkap. Sendable: dibuat di
    /// background lalu di-encode menjadi sumber JS di thread yang sama.
    private struct Payload: Encodable, Sendable {
        struct Bucket: Encodable, Sendable {
            var sel: [String] = []
            var raw: [String] = []
        }
        var generic = Bucket()
        var include: [String: Bucket] = [:]
        var exclude: [String: Bucket] = [:]
    }

    private struct GhosteryRule: Decodable {
        var trigger: Trigger
        var action: Action

        struct Trigger: Decodable {
            var urlFilter: String?
            var ifDomain: [String]?
            var unlessDomain: [String]?

            enum CodingKeys: String, CodingKey {
                case urlFilter = "url-filter"
                case ifDomain = "if-domain"
                case unlessDomain = "unless-domain"
            }
        }

        struct Action: Decodable {
            var type: String
            var selector: String?
        }
    }

    // nonisolated: jalan di Task.detached (background), tidak menyentuh
    // state @MainActor — hasilnya diserahkan lewat finishLoading.
    nonisolated private static func loadRulesFromBundle() -> LoadResult {
        var payload = Payload()
        var stats = Stats(rules: 0, generic: 0, domains: 0, skipped: 0)
        var domainSet = Set<String>()
        var filesLoaded = 0
        for number in 1...7 {
            guard let url = Bundle.main.url(forResource: "ghostery-rules-\(number)", withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode([GhosteryRule].self, from: data) else {
                continue
            }
            filesLoaded += 1
            for rule in decoded {
                // Hanya aturan kosmetik: pemblokiran jaringan itu urusan
                // NativeAdBlock, aturan url-filter tanpa host itu urusan
                // agent hostless — bukan dilewati, bukan urusan filter ini.
                guard rule.action.type == "css-display-none" else { continue }
                guard let selector = rule.action.selector, !selector.isEmpty,
                      rule.trigger.urlFilter == ".*" else {
                    stats.skipped += 1
                    continue
                }
                let kind = classifySelector(selector)
                guard kind != .invalid else {
                    stats.skipped += 1
                    continue
                }
                let ifDomains = (rule.trigger.ifDomain ?? []).map { $0.lowercased() }
                let unlessDomains = (rule.trigger.unlessDomain ?? []).map { $0.lowercased() }
                stats.rules += 1
                if ifDomains.isEmpty {
                    stats.generic += 1
                    add(selector, kind: kind, to: &payload.generic)
                    for domain in unlessDomains {
                        add(selector, kind: kind, to: &payload.exclude[domain, default: Payload.Bucket()])
                    }
                } else {
                    for domain in ifDomains {
                        add(selector, kind: kind, to: &payload.include[domain, default: Payload.Bucket()])
                        domainSet.insert(domain)
                    }
                    for domain in unlessDomains {
                        add(selector, kind: kind, to: &payload.exclude[domain, default: Payload.Bucket()])
                    }
                }
            }
        }
        guard filesLoaded > 0 else {
            return .failure("file ghostery-rules-*.json tidak ada di bundle")
        }
        // Rapikan: dedupe + urutkan tiap bucket (deterministik, hemat byte).
        // Kunci di-snapshot dulu ke Array — mengubah nilai sambil iterasi
        // view .keys langsung akan trap ("Dictionary mutated while being
        // enumerated") di Swift 6.
        dedupeBucket(&payload.generic)
        for key in Array(payload.include.keys) {
            if var bucket = payload.include[key] { dedupeBucket(&bucket); payload.include[key] = bucket }
        }
        for key in Array(payload.exclude.keys) {
            if var bucket = payload.exclude[key] { dedupeBucket(&bucket); payload.exclude[key] = bucket }
        }
        stats.domains = domainSet.count
        guard let source = buildSource(payload: payload) else {
            return .failure("gagal mengompilasi aturan kosmetik")
        }
        return .success(source: source, stats: stats)
    }

    nonisolated private static func add(_ selector: String, kind: SelectorKind, to bucket: inout Payload.Bucket) {
        switch kind {
        case .plain: bucket.sel.append(selector)
        case .raw: bucket.raw.append(selector)
        case .invalid: break // tidak pernah sampai sini (disaring dulu)
        }
    }

    nonisolated private static func dedupeBucket(_ bucket: inout Payload.Bucket) {
        bucket.sel = Array(Set(bucket.sel)).sorted()
        bucket.raw = Array(Set(bucket.raw)).sorted()
    }

    nonisolated private static func buildSource(payload: Payload) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(payload),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return cosmeticSource(payloadJSON: json)
    }

    // MARK: - Klasifikasi selector

    /// Klasifikasi selector Ghostery: .plain (selector biasa),
    /// .raw (sudah berupa aturan CSS lengkap `sel { decl; }` — 30 aturan
    /// di set saat ini, disuntik verbatim seperti yang dilakukan WebKit),
    /// .invalid (tanda kutip/kurung tidak seimbang — dibuang, dihitung
    /// skipped; di set saat ini 0).
    enum SelectorKind {
        case plain, raw, invalid
    }

    /// Jalan sekali dengan pelacakan string: karakter di dalam string
    /// (termasuk `{`, `}` dan tanda kutip yang di-escape backslash) tidak
    /// dihitung sebagai sintaks.
    nonisolated static func classifySelector(_ selector: String) -> SelectorKind {
        var depthParen = 0
        var depthBracket = 0
        var depthBrace = 0
        var stringDelim: Character?
        var sawBrace = false
        var headNonEmpty = false
        var index = selector.startIndex
        while index < selector.endIndex {
            let c = selector[index]
            if c == "\\" {
                // Escape: lewati karakter berikutnya apa pun itu.
                index = selector.index(after: index)
                if index < selector.endIndex { index = selector.index(after: index) }
                continue
            }
            if let delim = stringDelim {
                if c == delim { stringDelim = nil }
                index = selector.index(after: index)
                continue
            }
            switch c {
            case "\"", "'":
                stringDelim = c
            case "(":
                depthParen += 1
            case ")":
                depthParen -= 1
                if depthParen < 0 { return .invalid }
            case "[":
                depthBracket += 1
            case "]":
                depthBracket -= 1
                if depthBracket < 0 { return .invalid }
            case "{":
                depthBrace += 1
                if !sawBrace {
                    sawBrace = true
                    headNonEmpty = !selector[..<index].trimmingCharacters(in: .whitespaces).isEmpty
                }
            case "}":
                depthBrace -= 1
                if depthBrace < 0 { return .invalid }
            default:
                break
            }
            index = selector.index(after: index)
        }
        if stringDelim != nil || depthParen != 0 || depthBracket != 0 || depthBrace != 0 { return .invalid }
        if sawBrace { return headNonEmpty ? .raw : .invalid }
        return .plain
    }

    // MARK: - Sumber JS

    /// Sumber JS yang disuntik ke tiap tab baru. Data aturan (JSON)
    /// disisipkan sebagai literal — parse sekali per navigasi, lalu lookup
    /// per host (suffix walk, semantik WebKit). Pola adopsi shadow root
    /// diadaptasi dari CefUserScript.styleSheet (CefSwift).
    nonisolated static func cosmeticSource(payloadJSON: String) -> String {
        return #"""
        (() => {
          'use strict';
          // DATA: generic = selector tanpa if-domain; include/exclude =
          // domain -> { sel: [...], raw: [...] }. sel = selector biasa,
          // raw = sudah berupa aturan CSS lengkap (`sel { decl; }`).
          const DATA = \#(payloadJSON);
          const host = location.hostname.toLowerCase();
          const parts = host.split('.');
          let selectors = DATA.generic.sel.slice();
          let rawRules = DATA.generic.raw.slice();
          const excludeSel = new Set();
          const excludeRaw = new Set();
          for (let i = 0; i < parts.length; i++) {
            const suffix = parts.slice(i).join('.');
            const inc = DATA.include[suffix];
            if (inc) { selectors.push(...inc.sel); rawRules.push(...inc.raw); }
            const exc = DATA.exclude[suffix];
            if (exc) { for (const s of exc.sel) excludeSel.add(s); for (const r of exc.raw) excludeRaw.add(r); }
          }
          if (excludeSel.size) selectors = selectors.filter(s => !excludeSel.has(s));
          if (excludeRaw.size) rawRules = rawRules.filter(r => !excludeRaw.has(r));
          selectors = [...new Set(selectors)];
          rawRules = [...new Set(rawRules)];
          if (!selectors.length && !rawRules.length) return;
          // Adopsi stylesheet ke dokumen + shadow root yang sudah ada
          // maupun yang dibuat belakangan (pola CefUserScript.styleSheet).
          const adoptedSheets = [];
          function adoptSheet(sheet) {
            const adopt = root => { root.adoptedStyleSheets = [...root.adoptedStyleSheets, sheet]; };
            adopt(document);
            const visit = root => {
              for (const el of root.querySelectorAll('*')) {
                if (el.shadowRoot) { adopt(el.shadowRoot); visit(el.shadowRoot); }
              }
            };
            visit(document);
            adoptedSheets.push(sheet);
            if (!window.__mjrCosmeticHooked) {
              window.__mjrCosmeticHooked = true;
              const desc = Object.getOwnPropertyDescriptor(ShadowRoot.prototype, 'adoptedStyleSheets');
              if (desc && desc.set) {
                Object.defineProperty(ShadowRoot.prototype, 'adoptedStyleSheets', {
                  ...desc,
                  set(value) { desc.set.call(this, [...value, ...adoptedSheets.filter(s => !value.includes(s))]); }
                });
              }
              const attachShadow = Element.prototype.attachShadow;
              Element.prototype.attachShadow = function (options) {
                const root = attachShadow.call(this, options);
                for (const s of adoptedSheets) root.adoptedStyleSheets = [...root.adoptedStyleSheets, s];
                return root;
              };
            }
          }
          // Satu gumpal CSS: coba adopted stylesheet dulu (tembus shadow
          // root); kalau ada selector tidak valid di gumpal itu, fallback
          // ke <style> (parser <style> membuang aturan yang rusak satu per
          // satu, sisanya tetap jalan).
          function injectCSS(css) {
            try {
              const sheet = new CSSStyleSheet();
              sheet.replaceSync(css);
              adoptSheet(sheet);
            } catch (e) {
              try {
                const st = document.createElement('style');
                st.textContent = css;
                (document.head || document.documentElement).appendChild(st);
              } catch (e2) {}
            }
          }
          // Gumpal per 1000 selector supaya satu selector yang lolos
          // validasi tidak mematikan seluruh stylesheet.
          const CHUNK = 1000;
          for (let i = 0; i < selectors.length; i += CHUNK) {
            injectCSS(selectors.slice(i, i + CHUNK).join(',') + '{display:none!important}');
          }
          if (rawRules.length) injectCSS(rawRules.join('\n'));
        })();
        """#
    }
}
