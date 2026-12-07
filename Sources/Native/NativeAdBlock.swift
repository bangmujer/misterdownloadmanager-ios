import CefSwiftUI
import Foundation

// AdBlock native (slice 3; aturan tanpa host v1.1): aturan Ghostery
// (WebKit content-blocker JSON, sama seperti app iOS — 7 file
// ghostery-rules-N.json) diterjemahkan ke CefRequestFilter di profil CEF
// default.
//
// Cara kerja:
//  1. Saat app start, 7 file JSON (~16 MB, ~135 ribu aturan) dibaca di
//     background dan diindeks per host: tiap aturan block/ignore diambil
//     host literal terpanjang dari url-filter regex-nya (mis.
//     `.*\.doubleclick\.net.*` -> `doubleclick.net`).
//  2. Filter dipasang di CefProfile.default.requestFilter — berlaku untuk
//     semua tab (termasuk yang sudah terbuka) dan popup Chromium.
//  3. Tiap request: decide (di aktor IO CEF) menelusuri suffix host
//     (a.b.c -> b.c -> c), lalu evaluasi aturan kandidat: regex url-filter
//     penuh + jenis resource + load-type + if/unless-domain. Aturan
//     ignore-previous-rules yang cocok menang atas block (semantik WebKit).
//  4. Regex dikompilasi malas (lazy) per pola saat pertama dipakai dan
//     di-cache di aktor IO — hanya host yang benar-benar dikunjungi yang
//     membayar biaya kompilasi, bukan 135 ribu aturan di depan.
//  5. Aturan tanpa host (v1.1): diindeks substring — tiap pola diambil
//     literal run-nya, lalu satu gram-4 terlangka per run (lihat
//     literalRuns). Tiap request, decide menggeser jendela 4 huruf di URL
//     (lowercase); gram yang ada di indeks menarik kandidat, lalu regex
//     penuh + kondisi aturan yang memutuskan — sama seperti bucket host.
//     Aturan yang tidak punya gram (2 buah di data saat ini) dievaluasi
//     langsung di tiap request (scan-list; matches() menolak cepat lewat
//     resource-type/load-type/if-domain sebelum sampai regex).
//
// Cakupan jujur v1.1: SEMUA aturan block/ignore (111.590) tercakup —
// 109.132 terindeks per host, 2.456 terindeks substring, 2 di scan-list.
// Yang masih dilewati hanya aturan css-display-none (22.967, kosmetik,
// bukan pemblokiran jaringan — bagian agent kosmetik). Tidak ada
// over-blocking: indeks host maupun substring hanya pra-filter; keputusan
// akhir selalu dari regex + kondisi aturan yang lengkap.
//
// @Observable (bukan ObservableObject): view memegang shared sebagai
// @State dan membaca isEnabled/state di body — perubahan ter-track.
@MainActor @Observable
final class NativeAdBlock {
    static let shared = NativeAdBlock()

    enum State {
        case idle
        case loading
        case ready(rules: Int, hosts: Int, hostless: Int, skipped: Int)
        case failed(String)
    }

    private(set) var state: State = .idle

    /// Default ikut iOS (BrowserSettings.adBlockEnabled = true).
    var isEnabled: Bool = UserDefaults.standard.object(forKey: "NativeAdBlockEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "NativeAdBlockEnabled")
            applyFilter()
        }
    }

    private init() {}

    var statusText: String {
        switch state {
        case .idle: return "AdBlock belum dimuat"
        case .loading: return "Memuat aturan AdBlock…"
        case .ready(let rules, let hosts, let hostless, let skipped):
            return "AdBlock: \(rules) aturan, \(hosts) host, \(hostless) tanpa host" + (skipped > 0 ? " (\(skipped) aturan dilewati)" : "")
        case .failed(let message): return "AdBlock gagal dimuat: \(message)"
        }
    }

    func toggle() {
        isEnabled.toggle()
    }

    /// Muat aturan di background (sekali saja) lalu pasang filter ke
    /// profil. Dipanggil dari MJRNativeApp.init.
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
        case .success(let index, let hostlessIndex, let hostlessRules, let hostlessScan, let stats):
            // Serahkan indeks ke aktor IO dulu (await — supaya filter yang
            // dipasang sesudahnya langsung melihat indeks yang lengkap),
            // baru pasang filter ke profil.
            await NativeAdBlockFilter.install(index: index, hostlessIndex: hostlessIndex, hostlessRules: hostlessRules, hostlessScan: hostlessScan)
            state = .ready(rules: stats.rules, hosts: stats.hosts, hostless: stats.hostless, skipped: stats.skipped)
            applyFilter()
        case .failure(let message):
            state = .failed(message)
        }
    }

    private func applyFilter() {
        if isEnabled, case .ready = state {
            CefProfile.default.requestFilter = NativeAdBlockFilter.makeFilter()
        } else {
            CefProfile.default.requestFilter = nil
        }
    }

    // MARK: - Muat aturan

    private struct LoadStats {
        var rules: Int
        var hosts: Int
        var hostless: Int
        var skipped: Int
    }

    private enum LoadResult: Sendable {
        case success(
            index: [String: [NativeAdBlockRule]],
            hostlessIndex: [String: [Int]],
            hostlessRules: [NativeAdBlockRule],
            hostlessScan: [NativeAdBlockRule],
            stats: LoadStats
        )
        case failure(String)
    }

    private struct GhosteryRule: Decodable {
        var trigger: Trigger
        var action: Action

        struct Trigger: Decodable {
            var urlFilter: String
            var resourceType: [String]?
            var loadType: [String]?
            var ifDomain: [String]?
            var unlessDomain: [String]?

            enum CodingKeys: String, CodingKey {
                case urlFilter = "url-filter"
                case resourceType = "resource-type"
                case loadType = "load-type"
                case ifDomain = "if-domain"
                case unlessDomain = "unless-domain"
            }
        }

        struct Action: Decodable {
            var type: String
        }
    }

    // nonisolated: jalan di Task.detached (background), tidak menyentuh
    // state @MainActor — hasilnya diserahkan lewat finishLoading.
    nonisolated private static func loadRulesFromBundle() -> LoadResult {
        var index: [String: [NativeAdBlockRule]] = [:]
        var hostlessParsed: [NativeAdBlockRule] = []
        var rules = 0
        var skipped = 0
        var filesLoaded = 0
        for number in 1...7 {
            guard let url = Bundle.main.url(forResource: "ghostery-rules-\(number)", withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode([GhosteryRule].self, from: data) else {
                continue
            }
            filesLoaded += 1
            for rule in decoded {
                // Hanya pemblokiran jaringan: css-display-none itu kosmetik
                // (sembunyikan elemen), bukan blokir request — dilewati.
                guard rule.action.type == "block" || rule.action.type == "ignore-previous-rules" else {
                    skipped += 1
                    continue
                }
                guard let parsed = NativeAdBlockRule(
                    urlFilter: rule.trigger.urlFilter,
                    resourceTypeNames: rule.trigger.resourceType,
                    loadTypes: rule.trigger.loadType ?? [],
                    ifDomains: rule.trigger.ifDomain ?? [],
                    unlessDomains: rule.trigger.unlessDomain ?? [],
                    isIgnore: rule.action.type == "ignore-previous-rules") else {
                    skipped += 1
                    continue
                }
                if let hostKey = Self.hostKey(from: rule.trigger.urlFilter) {
                    index[hostKey, default: []].append(parsed)
                    rules += 1
                } else {
                    // Tanpa host literal: jangan dilewati (v1.1) — kumpulkan
                    // untuk indeks substring di bawah.
                    hostlessParsed.append(parsed)
                }
            }
        }
        guard filesLoaded > 0 else {
            return .failure("file ghostery-rules-*.json tidak ada di bundle")
        }
        let (hostlessIndex, hostlessRules, hostlessScan) = Self.buildHostlessIndex(from: hostlessParsed)
        rules += hostlessRules.count + hostlessScan.count
        return .success(
            index: index,
            hostlessIndex: hostlessIndex,
            hostlessRules: hostlessRules,
            hostlessScan: hostlessScan,
            stats: LoadStats(rules: rules, hosts: index.count, hostless: hostlessRules.count, skipped: skipped))
    }

    /// Host literal terpanjang di url-filter regex WebKit — host ditulis
    /// sebagai `doubleclick\.net` di regex. Dipakai sebagai kunci indeks;
    /// kalau tidak ada (pola parameter tracking dsb.), aturan masuk indeks
    /// substring v1.1 (buildHostlessIndex), bukan dilewati.
    /// nonisolated: dipakai dari loadRulesFromBundle (background).
    nonisolated static func hostKey(from urlFilter: String) -> String? {
        let pattern = #"([a-z0-9][a-z0-9\-]*\\\.)+[a-z]{2,}"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let range = NSRange(urlFilter.startIndex..., in: urlFilter)
        var best: String?
        for match in regex.matches(in: urlFilter, range: range) {
            guard let swiftRange = Range(match.range, in: urlFilter) else { continue }
            let host = urlFilter[swiftRange].replacingOccurrences(of: "\\.", with: ".").lowercased()
            if best == nil || host.count > best!.count { best = host }
        }
        return best
    }

    // MARK: - Indeks substring aturan tanpa host (v1.1)

    /// Literal run dari pola url-filter: deretan karakter yang PASTI muncul
    /// di URL kalau regex cocok (case-insensitive). Dipakai untuk indeks
    /// substring aturan tanpa host.
    ///
    /// Konservatif — false positive boleh (regex penuh yang memutuskan),
    /// false negative tidak: karakter literal yang di-escape masuk run;
    /// escape kelas memutus run; character class `[...]` dilewati utuh;
    /// grup `(...)` memutus run tapi isinya tetap dipindai (tiap cabang
    /// alternasi menyumbang gram sendiri — kalau regex cocok lewat satu
    /// cabang, gram cabang itu ada di URL); lookahead/lookbehind
    /// (`(?=` `(?!` `(?<=` `(?<!`) dan grup flag (`(?i)`) dilewati utuh
    /// karena isinya bukan substring yang dikonsumsi; kuantifier `{n,m}`
    /// dilewati; `*`/`?`/`{0...}` di akhir run membuat karakter terakhirnya
    /// opsional — dibuang dari run. nonisolated: dipakai dari
    /// loadRulesFromBundle (background).
    nonisolated static func literalRuns(from urlFilter: String) -> [String] {
        let chars = Array(urlFilter.lowercased())
        var runs: [String] = []
        var run: [Character] = []
        var i = 0
        func flush() {
            if !run.isEmpty {
                runs.append(String(run))
                run.removeAll(keepingCapacity: true)
            }
        }
        while i < chars.count {
            let c = chars[i]
            if c == "\\" {
                if i + 1 < chars.count {
                    // Escape yang literal (`\.` `\/` `\?` ...) masuk run;
                    // escape kelas (`\d` `\w` `\s` `\b` ...) memutus run.
                    if ".\\/()[]{}*+?^$|-,=&%#;:<>'\"!_~ ".contains(chars[i + 1]) {
                        run.append(chars[i + 1])
                        i += 2
                        continue
                    } else {
                        flush()
                        i += 2
                        continue
                    }
                }
                flush()
                i += 1
                continue
            }
            if c == "[" {
                flush()
                i += 1
                if i < chars.count && chars[i] == "^" { i += 1 }
                if i < chars.count && chars[i] == "]" { i += 1 }
                while i < chars.count && chars[i] != "]" {
                    if chars[i] == "\\" { i += 2 } else { i += 1 }
                }
                i += 1
                continue
            }
            if c == "(" {
                flush()
                if i + 1 < chars.count && chars[i + 1] == "?" {
                    let third = i + 2 < chars.count ? chars[i + 2] : nil
                    let fourth = i + 3 < chars.count ? chars[i + 3] : nil
                    if third == "=" || third == "!" || (third == "<" && (fourth == "=" || fourth == "!")) {
                        // Lookahead/lookbehind: lewati grup berimbang.
                        var depth = 1
                        var j = i + 1
                        while j < chars.count && depth > 0 {
                            if chars[j] == "\\" { j += 2; continue }
                            if chars[j] == "(" { depth += 1 }
                            else if chars[j] == ")" { depth -= 1 }
                            j += 1
                        }
                        i = j
                        continue
                    }
                    // Grup flag saja, mis. (?i) (?-i): lewati sampai ')'.
                    var j = i + 2
                    var isFlagOnly = true
                    while j < chars.count && chars[j] != ")" {
                        if !(chars[j].isLetter || chars[j] == "-") { isFlagOnly = false; break }
                        j += 1
                    }
                    if isFlagOnly && j < chars.count {
                        i = j + 1
                        continue
                    }
                    // (?: (?P< ... : breaker biasa, isi tetap dipindai.
                    i += 1
                    continue
                }
                i += 1
                continue
            }
            if c == "{" {
                // Kuantifier {n} {n,} {n,m}: lewati; kalau bukan
                // kuantifier, '{' literal (ICU memperlakukannya begitu).
                var j = i + 1
                var minText = ""
                while j < chars.count && chars[j].isNumber { minText.append(chars[j]); j += 1 }
                var hasComma = false
                if j < chars.count && chars[j] == "," { hasComma = true; j += 1 }
                var maxText = ""
                while j < chars.count && chars[j].isNumber { maxText.append(chars[j]); j += 1 }
                if j < chars.count && chars[j] == "}" && (!minText.isEmpty || !maxText.isEmpty) {
                    // {0...} dan {,m} membolehkan nol — karakter terakhir
                    // run jadi opsional.
                    if (minText == "0" || (minText.isEmpty && hasComma)) && !run.isEmpty {
                        run.removeLast()
                    }
                    flush()
                    i = j + 1
                    continue
                }
                run.append(c)
                i += 1
                continue
            }
            if c == "." || c == "*" || c == "+" || c == "?" || c == "|" || c == ")" || c == " " || c == "^" || c == "$" {
                if (c == "*" || c == "?") && !run.isEmpty {
                    run.removeLast()
                }
                flush()
                i += 1
                continue
            }
            run.append(c)
            i += 1
        }
        flush()
        return runs
    }

    /// Semua gram-4 (substring 4 huruf) dari satu literal run.
    nonisolated private static func fourGrams(of run: String) -> [String] {
        guard run.count >= 4 else { return [] }
        var grams: [String] = []
        grams.reserveCapacity(run.count - 3)
        var start = run.startIndex
        while true {
            guard let end = run.index(start, offsetBy: 4, limitedBy: run.endIndex) else { break }
            grams.append(String(run[start..<end]))
            if end == run.endIndex { break }
            start = run.index(after: start)
        }
        return grams
    }

    /// Gram terlangka dalam satu run (frekuensi global; seri dimenangkan
    /// gram yang muncul paling awal). Gram langka = paling sedikit kandidat
    /// palsu saat decide.
    nonisolated private static func rarestGram(of run: String, frequency: [String: Int]) -> String? {
        var best: String?
        var bestFrequency = Int.max
        for gram in fourGrams(of: run) {
            let count = frequency[gram, default: 0]
            if count < bestFrequency {
                best = gram
                bestFrequency = count
            }
        }
        return best
    }

    /// Bangun indeks substring dari aturan tanpa host. Dua pass: (1) hitung
    /// frekuensi tiap gram-4 di semua aturan; (2) tiap aturan didaftarkan
    /// di bawah satu gram terlangka PER RUN (satu run = satu cabang
    /// alternasi — kalau regex cocok lewat cabang itu, gramnya ada di URL).
    /// Aturan yang tidak punya gram (tidak ada run >= 4 huruf) masuk
    /// scan-list — dievaluasi langsung di tiap request. Kembalian: indeks
    /// (gram -> posisi aturan), daftar aturan terindeks, scan-list.
    nonisolated private static func buildHostlessIndex(from parsed: [NativeAdBlockRule])
        -> (index: [String: [Int]], rules: [NativeAdBlockRule], scan: [NativeAdBlockRule])
    {
        var runsPerRule: [[String]] = []
        runsPerRule.reserveCapacity(parsed.count)
        var gramFrequency: [String: Int] = [:]
        for rule in parsed {
            let runs = Self.literalRuns(from: rule.urlFilter)
            runsPerRule.append(runs)
            var seenInRule = Set<String>()
            for run in runs {
                for gram in Self.fourGrams(of: run) where seenInRule.insert(gram).inserted {
                    gramFrequency[gram, default: 0] += 1
                }
            }
        }
        var index: [String: [Int]] = [:]
        var rules: [NativeAdBlockRule] = []
        var scan: [NativeAdBlockRule] = []
        for i in parsed.indices {
            var chosen = Set<String>()
            for run in runsPerRule[i] {
                if let gram = Self.rarestGram(of: run, frequency: gramFrequency) {
                    chosen.insert(gram)
                }
            }
            if chosen.isEmpty {
                scan.append(parsed[i])
                continue
            }
            let position = rules.count
            rules.append(parsed[i])
            for gram in chosen {
                index[gram, default: []].append(position)
            }
        }
        return (index: index, rules: rules, scan: scan)
    }
}

// MARK: - Aturan + decide (aktor IO CEF)

/// Satu aturan Ghostery yang sudah diindeks per host. Sendable: dibuat di
/// background lalu diserahkan ke aktor IO.
struct NativeAdBlockRule: Sendable {
    var urlFilter: String
    var resourceTypes: Set<CefResourceRequest.ResourceType>?
    var thirdPartyOnly: Bool
    var firstPartyOnly: Bool
    var ifDomains: [String]
    var unlessDomains: [String]
    var isIgnore: Bool

    init?(urlFilter: String, resourceTypeNames: [String]?, loadTypes: [String], ifDomains: [String], unlessDomains: [String], isIgnore: Bool) {
        self.urlFilter = urlFilter
        if let names = resourceTypeNames, !names.isEmpty {
            var types = Set<CefResourceRequest.ResourceType>()
            for name in names {
                guard let mapped = Self.cefResourceType(for: name) else { return nil }
                types.insert(mapped)
            }
            resourceTypes = types
        } else {
            resourceTypes = nil
        }
        thirdPartyOnly = loadTypes.contains("third-party")
        firstPartyOnly = loadTypes.contains("first-party")
        self.ifDomains = ifDomains.map { $0.lowercased() }
        self.unlessDomains = unlessDomains.map { $0.lowercased() }
        self.isIgnore = isIgnore
    }

    /// WebKit resource-type -> CEF. "popup" itu navigasi dokumen baru
    /// (mainFrame di CEF); "websocket" tidak punya jenis sendiri di CEF
    /// (datang sebagai sub-resource -> other).
    static func cefResourceType(for webKit: String) -> CefResourceRequest.ResourceType? {
        switch webKit {
        case "document": return .mainFrame
        case "image": return .image
        case "style-sheet": return .stylesheet
        case "script": return .script
        case "font": return .font
        case "media": return .media
        case "xmlhttprequest": return .fetch
        case "ping": return .ping
        case "popup": return .mainFrame
        case "websocket": return .other
        case "other": return .other
        default: return nil
        }
    }

    /// Evaluasi lengkap satu aturan terhadap satu request. Dipanggil dari
    /// aktor IO — regex di-cache di sana (lihat NativeAdBlockFilter).
    @CefIOActor func matches(request: CefResourceRequest, urlString: String) -> Bool {
        if let types = resourceTypes, !types.contains(request.resourceType) { return false }
        if thirdPartyOnly && !request.isThirdParty { return false }
        if firstPartyOnly && request.isThirdParty { return false }
        let documentHost = request.firstPartyURL?.host() ?? request.initiator?.host()
        if !ifDomains.isEmpty {
            guard let documentHost, ifDomains.contains(where: { Self.isHostOrSubdomain(documentHost, of: $0) }) else { return false }
        }
        if !unlessDomains.isEmpty, let documentHost,
           unlessDomains.contains(where: { Self.isHostOrSubdomain(documentHost, of: $0) }) {
            return false
        }
        let regex = NativeAdBlockFilter.regex(for: urlFilter)
        let range = NSRange(urlString.startIndex..., in: urlString)
        return regex.firstMatch(in: urlString, range: range) != nil
    }

    static func isHostOrSubdomain(_ host: String, of domain: String) -> Bool {
        let host = host.lowercased()
        return host == domain || host.hasSuffix("." + domain)
    }
}

/// Filter + state yang hidup di aktor IO CEF (decide jalan di thread IO
/// Chromium dan tidak boleh menunggu main thread — state di sini tidak
/// butuh lock).
enum NativeAdBlockFilter {
    @CefIOActor static var index: [String: [NativeAdBlockRule]] = [:]
    @CefIOActor static var regexCache: [String: NSRegularExpression] = [:]
    /// Indeks substring aturan tanpa host (v1.1): gram-4 -> posisi aturan
    /// di hostlessRules. Scan-list: aturan tanpa gram, dievaluasi langsung.
    @CefIOActor static var hostlessIndex: [String: [Int]] = [:]
    @CefIOActor static var hostlessRules: [NativeAdBlockRule] = []
    @CefIOActor static var hostlessScan: [NativeAdBlockRule] = []

    @CefIOActor static func install(index: [String: [NativeAdBlockRule]], hostlessIndex: [String: [Int]], hostlessRules: [NativeAdBlockRule], hostlessScan: [NativeAdBlockRule]) {
        self.index = index
        self.hostlessIndex = hostlessIndex
        self.hostlessRules = hostlessRules
        self.hostlessScan = hostlessScan
    }

    static func makeFilter() -> CefRequestFilter {
        // Tanpa hosts/urlPatterns/resourceTypes: filter "mau" semua request
        // dan decide yang menyaring (dict lookup per request — cepat).
        CefRequestFilter { request in decide(request) }
    }

    /// Keputusan per request. Ignore yang cocok menang atas block
    /// (semantik WebKit ignore-previous-rules): karena itu semua bucket
    /// suffix dicek dulu sebelum memutuskan block. Aturan tanpa host ikut
    /// dinilai dengan cara yang sama (gram substring + scan-list) — ignore
    /// hostless yang cocok juga menang atas block.
    @CefIOActor static func decide(_ request: CefResourceRequest) -> CefResourceRequestAction {
        guard let url = request.url, let host = url.host()?.lowercased(), !host.isEmpty else { return .allow }
        let urlString = url.absoluteString
        var sawBlock = false
        var labels = host.split(separator: ".")
        while !labels.isEmpty {
            let suffix = labels.joined(separator: ".")
            if let rules = index[suffix] {
                for rule in rules where rule.matches(request: request, urlString: urlString) {
                    if rule.isIgnore { return .allow }
                    sawBlock = true
                }
            }
            labels.removeFirst()
        }
        // Aturan tanpa host (v1.1): geser jendela 4 huruf di URL
        // (lowercase). Tiap gram yang ada di indeks menarik kandidat; regex
        // penuh + kondisi aturan yang memutuskan — sama seperti bucket host.
        let lowerChars = Array(urlString.lowercased())
        if lowerChars.count >= 4 {
            var seen = Set<Int>()
            for start in 0...(lowerChars.count - 4) {
                let gram = String(lowerChars[start..<(start + 4)])
                guard let positions = hostlessIndex[gram] else { continue }
                for position in positions where seen.insert(position).inserted {
                    let rule = hostlessRules[position]
                    if rule.matches(request: request, urlString: urlString) {
                        if rule.isIgnore { return .allow }
                        sawBlock = true
                    }
                }
            }
        }
        // Aturan tanpa gram (cuma 2 buah di data saat ini) dievaluasi
        // langsung; matches() menolak cepat lewat resource-type/load-type/
        // if-domain sebelum sampai regex.
        for rule in hostlessScan where rule.matches(request: request, urlString: urlString) {
            if rule.isIgnore { return .allow }
            sawBlock = true
        }
        return sawBlock ? .block : .allow
    }

    /// Kompilasi malas per pola (case-insensitive, seperti WebKit).
    /// Pola yang gagal compile dianggap tidak pernah cocok (fail-open).
    @CefIOActor static func regex(for pattern: String) -> NSRegularExpression {
        if let cached = regexCache[pattern] { return cached }
        let compiled = (try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]))
            ?? (try! NSRegularExpression(pattern: "(?!)", options: []))
        regexCache[pattern] = compiled
        return compiled
    }
}
