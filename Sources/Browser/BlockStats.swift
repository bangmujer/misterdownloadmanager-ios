import Foundation
import Combine

/// Brave-style block statistics, measured the only way WKWebView
/// allows an app to measure them: the page itself reports loads
/// that failed, and the native side counts the ones whose host is
/// on MJR Browser's own tracker/ad block lists.
///
/// This is NOT a WebKit report. WKContentRuleList has no callback
/// and no count API — WebKit never tells the app what it blocked
/// (Brave can show exact counts because it ships its own Rust
/// filtering engine that counts as it filters; MJR Browser hands compiled
/// lists to WebKit and gets nothing back). The numbers here are
/// real failed loads observed on real pages, labelled "terdeteksi"
/// (detected), with honest limits:
/// - Main-frame loads only. Subframe internals are invisible to the
///   main frame's script.
/// - Matching is against MJR Browser's curated host lists (builtin +
///   extra + the user's custom filters), NOT against the ~134k
///   Ghostery regexes: those are URL-pattern regexes, not hosts,
///   and host extraction from them yields junk (verified 2 Dec
///   2026: 100k+ "hosts" including fragments like "0.gif").
///   A tracker Ghostery blocks but no curated list names is blocked
///   yet uncounted — the count understates, never invents.
/// - A tracker/ad host that fails for a network reason is counted
///   too: failure + list match is the signal, and the two cannot be
///   told apart from inside the page. First-party failures (the
///   page's own host) are never counted.
enum BlockStats {
    /// Document-start script: reports failed subresource loads.
    /// Error events (capture phase) catch failed <script>/<link>/
    /// <img>/<iframe> elements; fetch/XHR wrappers catch failed
    /// script-initiated requests. Reports are deduped per URL per
    /// page. The script never blocks, modifies, or inspects page
    /// content — it only observes load failures.
    static let script = """
    (function() {
      if (window.__mjrBlockStatsInstalled) return;
      window.__mjrBlockStatsInstalled = true;
      var seen = {};
      function report(raw) {
        var u = raw;
        try { u = new URL(raw, document.baseURI).href; } catch (e) { return; }
        if (seen[u]) return;
        seen[u] = true;
        try { window.webkit.messageHandlers.mjrBlockStats.postMessage({ url: u, page: location.hostname }); } catch (e2) {}
      }
      function urlOf(el) {
        var u = '';
        try {
          if (el.tagName === 'SOURCE' && el.parentElement) { u = el.parentElement.currentSrc || el.parentElement.src || ''; }
          else { u = el.currentSrc || el.src || el.href || ''; }
        } catch (e) {}
        return u;
      }
      document.addEventListener('error', function(e) {
        var t = e.target;
        if (!t || t === window || t === document) return;
        var u = urlOf(t);
        if (u) report(u);
      }, true);
      try {
        var ofetch = window.fetch;
        if (ofetch && !ofetch.__mjrWrapped) {
          var nf = function() {
            var first = arguments[0];
            var u = (typeof first === 'string') ? first : (first && first.url) || '';
            return ofetch.apply(this, arguments).then(function(r) { return r; }, function(err) { if (u) report(u); throw err; });
          };
          nf.__mjrWrapped = true;
          window.fetch = nf;
        }
      } catch (e) {}
      try {
        var oopen = XMLHttpRequest.prototype.open;
        var osend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(m, u) { try { this.__mjrURL = u; } catch (e) {} return oopen.apply(this, arguments); };
        XMLHttpRequest.prototype.send = function() {
          var self = this;
          try {
            self.addEventListener('readystatechange', function() {
              if (self.readyState === 4 && self.status === 0 && self.__mjrURL) report(self.__mjrURL);
            });
          } catch (e) {}
          return osend.apply(this, arguments);
        };
      } catch (e2) {}
    })()
    """

    struct Pattern {
        let host: String
        let pathPrefix: String?
    }

    /// Host/path patterns from MJR Browser's always-on block lists. The
    /// strict-tracker list is deliberately excluded: it only applies
    /// in strict protection mode, so counting it unconditionally
    /// would mislabel unblocked loads as blocked.
    static func patterns(settings: BrowserSettings) -> [Pattern] {
        var out: [Pattern] = []
        func add(_ raw: String) {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty, !s.hasPrefix("@@"), !s.hasPrefix("/") else { return }
            if s.hasPrefix("||") { s = String(s.dropFirst(2)) }
            else if s.hasPrefix("*.") { s = String(s.dropFirst(2)) }
            if s.hasPrefix("*") || s.hasSuffix("*") { return }
            if let scheme = s.range(of: "://") { s = String(s[scheme.upperBound...]) }
            let parts = s.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            let host = parts[0].lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !host.isEmpty, host.contains(".") else { return }
            let path: String? = parts.count > 1 ? "/" + parts[1] : nil
            out.append(Pattern(host: host, pathPrefix: path))
        }
        for p in AdBlockRules.builtinPatterns { add(p) }
        for p in AdBlockRules.extraAdDomains { add(p) }
        if settings.customAdBlockEnabled {
            for f in settings.customBlockFilters { add(f) }
        }
        return out
    }

    static func allowHosts(settings: BrowserSettings) -> [String] {
        var out: [String] = []
        for raw in settings.customAllowFilters {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("@@") { s = String(s.dropFirst(2)) }
            if s.hasPrefix("||") { s = String(s.dropFirst(2)) }
            else if s.hasPrefix("*.") { s = String(s.dropFirst(2)) }
            if s.hasPrefix("*") || s.hasSuffix("*") || s.hasPrefix("/") { continue }
            if let scheme = s.range(of: "://") { s = String(s[scheme.upperBound...]) }
            let host = s.split(separator: "/", maxSplits: 1)[0].lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if !host.isEmpty, host.contains(".") { out.append(host) }
        }
        return out
    }

    /// True when the URL's host is on a block list (and not allowlisted).
    /// Path-qualified patterns require the URL path to match too.
    static func isBlocked(url: URL, settings: BrowserSettings) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        func hostMatches(_ host: String, _ listed: String) -> Bool {
            host == listed || host.hasSuffix("." + listed)
        }
        for listed in allowHosts(settings: settings) where hostMatches(host, listed) { return false }
        let path = url.path
        for p in patterns(settings: settings) {
            guard hostMatches(host, p.host) else { continue }
            if let prefix = p.pathPrefix, !path.hasPrefix(prefix) { continue }
            return true
        }
        return false
    }
}

/// Persisted, aggregated block counts. Daily buckets are kept 30
/// days; all-time totals are capped (smallest hosts dropped first).
/// Nothing leaves the device.
final class BlockStatsStore: ObservableObject {
    struct DayBucket: Codable {
        var hosts: [String: Int] = [:]
        var pages: [String: Int] = [:]
    }
    struct Persisted: Codable {
        var daily: [String: DayBucket] = [:]
        var allTimeHosts: [String: Int] = [:]
        var allTimePages: [String: Int] = [:]
    }
    struct Snapshot {
        var blocked7 = 0
        var sites7 = 0
        var total = 0
        var topHosts: [(host: String, count: Int)] = []
        var topPages: [(host: String, count: Int)] = []
    }

    @Published private(set) var snapshot = Snapshot()

    private var persisted = Persisted()
    private var saveWork: DispatchWorkItem?

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mjr-block-stats.json")
    }

    init() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(Persisted.self, from: data) {
            persisted = decoded
        }
        prune()
        recompute()
    }

    /// Records one detected block, unless the failed host is the
    /// page's own host (same site either direction) — a site's own
    /// broken resource is not a tracker block.
    func recordIfBlocked(pageHost: String, url: URL, settings: BrowserSettings) {
        guard BlockStats.isBlocked(url: url, settings: settings),
              let host = url.host?.lowercased(), !host.isEmpty else { return }
        let page = pageHost.lowercased()
        guard host != page, !host.hasSuffix("." + page), !page.hasSuffix("." + host) else { return }
        let day = Self.dayFormatter.string(from: Date())
        persisted.daily[day, default: DayBucket()].hosts[host, default: 0] += 1
        persisted.daily[day, default: DayBucket()].pages[page, default: 0] += 1
        persisted.allTimeHosts[host, default: 0] += 1
        persisted.allTimePages[page, default: 0] += 1
        recompute()
        scheduleSave()
    }

    private func recompute() {
        let cal = Calendar.current
        var blocked7 = 0
        var sites7 = Set<String>()
        for offset in 0..<7 {
            let day = cal.date(byAdding: .day, value: -offset, to: Date()) ?? Date()
            let key = Self.dayFormatter.string(from: day)
            if let bucket = persisted.daily[key] {
                blocked7 += bucket.hosts.values.reduce(0, +)
                sites7.formUnion(bucket.pages.keys)
            }
        }
        snapshot = Snapshot(
            blocked7: blocked7,
            sites7: sites7.count,
            total: persisted.allTimeHosts.values.reduce(0, +),
            topHosts: persisted.allTimeHosts.sorted { $0.value > $1.value }.prefix(20).map { (host: $0.key, count: $0.value) },
            topPages: persisted.allTimePages.sorted { $0.value > $1.value }.prefix(10).map { (host: $0.key, count: $0.value) }
        )
    }

    private func prune() {
        let cal = Calendar.current
        let cutoff = cal.date(byAdding: .day, value: -30, to: Date()) ?? .distantPast
        let cutoffKey = Self.dayFormatter.string(from: cutoff)
        persisted.daily = persisted.daily.filter { $0.key >= cutoffKey }
        if persisted.allTimeHosts.count > 500 {
            persisted.allTimeHosts = Dictionary(
                persisted.allTimeHosts.sorted { $0.value > $1.value }.prefix(500).map { ($0.key, $0.value) },
                uniquingKeysWith: { first, _ in first }
            )
        }
        if persisted.allTimePages.count > 500 {
            persisted.allTimePages = Dictionary(
                persisted.allTimePages.sorted { $0.value > $1.value }.prefix(500).map { ($0.key, $0.value) },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.prune()
            if let data = try? JSONEncoder().encode(self.persisted) {
                try? data.write(to: self.fileURL, options: .atomic)
            }
        }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }
}
