import CefSwiftUI
import Foundation

// AdBlock native (slice 3): aturan Ghostery (WebKit content-blocker JSON,
// sama seperti app iOS — 7 file ghostery-rules-N.json) diterjemahkan ke
// CefRequestFilter di profil CEF default.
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
//
// Cakupan jujur v1: ~81% aturan block/ignore punya host literal dan
// terindeks; aturan tanpa host (~19%, umumnya pola parameter tracking
// seperti `.*&rb=&uuid=.*`) dan aturan css-display-none (kosmetik, bukan
// pemblokiran jaringan) dilewati — dicatat di status + laporan sebagai
// sisa. Tidak ada over-blocking: indeks host hanya pra-filter; keputusan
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
        case ready(rules: Int, hosts: Int, skipped: Int)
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
        case .ready(let rules, let hosts, let skipped):
            return "AdBlock: \(rules) aturan, \(hosts) host" + (skipped > 0 ? " (\(skipped) aturan dilewati)" : "")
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
        case .success(let index, let stats):
            // Serahkan indeks ke aktor IO dulu (await — supaya filter yang
            // dipasang sesudahnya langsung melihat indeks yang lengkap),
            // baru pasang filter ke profil.
            await NativeAdBlockFilter.install(index: index)
            state = .ready(rules: stats.rules, hosts: stats.hosts, skipped: stats.skipped)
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
        var skipped: Int
    }

    private enum LoadResult: Sendable {
        case success(index: [String: [NativeAdBlockRule]], stats: LoadStats)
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
                guard let hostKey = Self.hostKey(from: rule.trigger.urlFilter) else {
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
                index[hostKey, default: []].append(parsed)
                rules += 1
            }
        }
        guard filesLoaded > 0 else {
            return .failure("file ghostery-rules-*.json tidak ada di bundle")
        }
        return .success(index: index, stats: LoadStats(rules: rules, hosts: index.count, skipped: skipped))
    }

    /// Host literal terpanjang di url-filter regex WebKit — host ditulis
    /// sebagai `doubleclick\.net` di regex. Dipakai sebagai kunci indeks;
    /// kalau tidak ada (pola parameter tracking dsb.), aturan dilewati.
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

    @CefIOActor static func install(index: [String: [NativeAdBlockRule]]) {
        self.index = index
    }

    static func makeFilter() -> CefRequestFilter {
        // Tanpa hosts/urlPatterns/resourceTypes: filter "mau" semua request
        // dan decide yang menyaring (dict lookup per request — cepat).
        CefRequestFilter { request in decide(request) }
    }

    /// Keputusan per request. Ignore yang cocok menang atas block
    /// (semantik WebKit ignore-previous-rules): karena itu semua bucket
    /// suffix dicek dulu sebelum memutuskan block.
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
