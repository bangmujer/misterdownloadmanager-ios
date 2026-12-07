import Foundation

// Perkakas forensik native: salinan (hampir) verbatim dari
// Sources/Browser/ForensicsTools.swift (iOS) yang murni Foundation —
// tanpa UIKit, tanpa dependensi target iOS. Yang TIDAK dibawa:
//  - CurlBuilder.command(for: DevNetworkEntry) — DevNetworkEntry tidak
//    ada di target native (punya DevTools iOS).
//  - EndpointExtractor.sendToApiTester — ApiTesterStore iOS tidak ada
//    di target native (API Tester native ada di slice 4, store berbeda).
//  - HARBuilder, JSBeautifier, ResponseSaver, semua *ScriptBuilder dan
//    koleksi Postman/OpenAPI/Insomnia/Burp, laporan DRM PDF, analisis
//    header keamanan — format ekspor tambahan, bukan inti forensik;
//    dicatat sebagai follow-up di laporan slice.
enum CurlBuilder {
    /// Builds a curl command for a request. Headers curl sets itself
    /// (host, content-length) are skipped; single quotes are shell-escaped.
    static func command(method: String, url: String, headers: [String: String], body: String) -> String {
        var parts: [String] = ["curl"]
        let m = method.uppercased()
        if m != "GET" { parts.append("-X " + m) }
        parts.append("'" + escape(url) + "'")
        for (k, v) in headers.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
            let lk = k.lowercased()
            if lk == "host" || lk == "content-length" { continue }
            parts.append("-H '" + escape(k + ": " + v) + "'")
        }
        if !body.isEmpty && m != "GET" && m != "HEAD" {
            parts.append("--data-raw '" + escape(body) + "'")
        }
        return parts.joined(separator: " ")
    }


    static func command(for event: ForensicEvent) -> String {
        command(method: event.method, url: event.url, headers: event.reqHeaders, body: event.reqBody)
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "'", with: "'\\''")
    }
}


struct ApiEndpoint: Identifiable {
    var id: String { method + " " + baseURL }
    var method: String
    var baseURL: String
    var queryNames: [String]
    var count: Int
}

enum EndpointExtractor {
    /// Groups the requests a page actually made into endpoints (method +
    /// path), keeping the query parameter names. Navigation and media
    /// (.m3u8/.mp4 segments, images) are skipped; API-looking calls
    /// (/api/, JSON responses, cross-host calls) sort first.
    static func extract(from events: [ForensicEvent], pageHost: String?) -> [ApiEndpoint] {
        var grouped: [String: ApiEndpoint] = [:]
        for e in events where e.kind == .request {
            guard let url = URL(string: e.url), let host = url.host else { continue }
            let path = url.path
            if path.hasSuffix(".m3u8") || path.hasSuffix(".ts") || path.hasSuffix(".mp4") || path.hasSuffix(".png") || path.hasSuffix(".jpg") || path.hasSuffix(".jpeg") || path.hasSuffix(".gif") || path.hasSuffix(".webp") || path.hasSuffix(".svg") || path.hasSuffix(".css") || path.hasSuffix(".woff2") || path.hasSuffix(".woff") { continue }
            let base = (url.scheme ?? "https") + "://" + host + path
            let key = e.method.uppercased() + " " + base
            let names = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { $0.name }
            if var g = grouped[key] {
                g.count += 1
                for n in names where !g.queryNames.contains(n) { g.queryNames.append(n) }
                grouped[key] = g
            } else {
                grouped[key] = ApiEndpoint(method: e.method.uppercased(), baseURL: base, queryNames: names, count: 1)
            }
        }
        return grouped.values.sorted { a, b in
            let aScore = score(a, pageHost: pageHost)
            let bScore = score(b, pageHost: pageHost)
            if aScore != bScore { return aScore > bScore }
            return a.count > b.count
        }
    }

    private static func score(_ e: ApiEndpoint, pageHost: String?) -> Int {
        var s = 0
        if e.baseURL.contains("/api/") { s += 3 }
        if let host = URL(string: e.baseURL)?.host, host != pageHost { s += 1 }
        if !e.queryNames.isEmpty { s += 1 }
        return s
    }

}



enum StorageExporter {
    static func export(cookies: String, local: [String: String], session: [String: String], host: String) -> URL? {
        let dict: [String: Any] = [
            "host": host,
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "cookies": cookies,
            "localStorage": local,
            "sessionStorage": session
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) else { return nil }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        let name = "Storage-" + host.replacingOccurrences(of: ".", with: "-") + "-" + f.string(from: Date()) + ".json"
        let url = NativeForensicsStore.downloadsDirectory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: NativeForensicsStore.downloadsDirectory, withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        } catch { return nil }
    }
}


struct SinkFinding: Identifiable {
    var id = UUID()
    var file: String
    var line: Int
    var kind: String
    var snippet: String
}

enum SinkScanner {
    static func scan(text: String, file: String) -> [SinkFinding] {
        var out: [SinkFinding] = []
        let sinks: [(String, String)] = [
            ("innerHTML", "innerHTML"), ("outerHTML", "outerHTML"),
            ("document.write", "document.write"), ("eval\\(", "eval"),
            ("insertAdjacentHTML", "insertAdjacentHTML"),
            ("setTimeout\\(\\s*['\"]", "setTimeout(string)"),
            ("setInterval\\(\\s*['\"]", "setInterval(string)")
        ]
        let sources: [(String, String)] = [
            ("location\\.hash", "location.hash"), ("location\\.search", "location.search"),
            ("document\\.cookie", "document.cookie"), ("localStorage\\.getItem", "localStorage"),
            ("sessionStorage\\.getItem", "sessionStorage")
        ]
        let lines = text.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() {
            for (pattern, label) in sinks {
                if (try? NSRegularExpression(pattern: pattern))?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    out.append(SinkFinding(file: file, line: i + 1, kind: "Sink: " + label, snippet: String(line.prefix(160))))
                    break
                }
            }
            for (pattern, label) in sources {
                if (try? NSRegularExpression(pattern: pattern))?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    out.append(SinkFinding(file: file, line: i + 1, kind: "Source: " + label, snippet: String(line.prefix(160))))
                    break
                }
            }
        }
        return out
    }
}


struct SecretFinding: Identifiable {
    var id = UUID()
    var file: String
    var pattern: String
    var severity: String
    var value: String
    var line: Int
    var context: String
}

enum SecretScanner {
    struct Pattern {
        var name: String
        var severity: String
        var regex: String
    }

    static let patterns: [Pattern] = [
        Pattern(name: "AWS Access Key", severity: "Tinggi", regex: "AKIA[0-9A-Z]{16}"),
        Pattern(name: "GitHub Token", severity: "Tinggi", regex: "(ghp|gho|ghu|ghs|ghr|github_pat)_[A-Za-z0-9_]{20,}"),
        Pattern(name: "OpenAI Key", severity: "Tinggi", regex: "sk-(proj-)?[A-Za-z0-9_-]{20,}"),
        Pattern(name: "Google API Key", severity: "Tinggi", regex: "AIza[0-9A-Za-z_\\-]{35}"),
        Pattern(name: "Slack Token", severity: "Tinggi", regex: "xox[baprs]-[A-Za-z0-9\\-]{10,}"),
        Pattern(name: "Stripe Key", severity: "Tinggi", regex: "(sk|pk)_(live|test)_[A-Za-z0-9]{16,}"),
        Pattern(name: "SendGrid Key", severity: "Tinggi", regex: "SG\\.[A-Za-z0-9_\\-]{22}\\.[A-Za-z0-9_\\-]{43}"),
        Pattern(name: "Private Key", severity: "Tinggi", regex: "-----BEGIN (RSA |EC |OPENSSH |)PRIVATE KEY-----"),
        Pattern(name: "JWT", severity: "Sedang", regex: "eyJ[A-Za-z0-9_\\-]+\\.eyJ[A-Za-z0-9_\\-]+\\.[A-Za-z0-9_\\-]+"),
        Pattern(name: "Bearer Token", severity: "Sedang", regex: "Bearer [A-Za-z0-9._\\-]{20,}"),
        Pattern(name: "Secret Assignment", severity: "Sedang", regex: "(?i)(api[_-]?key|api[_-]?secret|secret[_-]?key|access[_-]?token|auth[_-]?token|client[_-]?secret)\\s*[:=]\\s*['\"][^'\"]{8,}['\"]"),
        Pattern(name: "Password Assignment", severity: "Sedang", regex: "(?i)(password|passwd)\\s*[:=]\\s*['\"][^'\"]{4,}['\"]")
    ]

    /// Scans one JS source for hardcoded secrets. Returns one finding per
    /// match (value truncated to 120 chars; the full value is one tap away
    /// via the copy button in the UI).
    static func scan(text: String, file: String) -> [SecretFinding] {
        var out: [SecretFinding] = []
        let lines = text.components(separatedBy: "\n")
        var lineStart = 0
        var lineStarts: [Int] = []
        for line in lines { lineStarts.append(lineStart); lineStart += line.count + 1 }
        func lineNumber(for offset: Int) -> Int {
            var lo = 0, hi = lineStarts.count - 1, ans = 1
            while lo <= hi {
                let mid = (lo + hi) / 2
                if lineStarts[mid] <= offset { ans = mid + 1; lo = mid + 1 } else { hi = mid - 1 }
            }
            return ans
        }
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p.regex) else { continue }
            let ns = text as NSString
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let value = ns.substring(with: m.range)
                let ln = lineNumber(for: m.range.location)
                let ctx = (ln >= 1 && ln <= lines.count) ? lines[ln - 1].trimmingCharacters(in: .whitespaces).prefix(160) : ""
                out.append(SecretFinding(file: file, pattern: p.name, severity: p.severity, value: String(value.prefix(120)), line: ln, context: String(ctx)))
            }
        }
        return out
    }
}


struct AutoDecode: Identifiable {
    var id = UUID()
    var label: String
    var value: String
}

enum AutoDecoder {
    /// Tries to decode a value: JWT (header + payload), base64 / base64url,
    /// hex, and URL percent-encoding. Returns only decodings that produce
    /// readable text different from the input (max 5).
    static func decodings(for input: String) -> [AutoDecode] {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return [] }
        var out: [AutoDecode] = []
        func add(_ label: String, _ value: String) {
            guard !value.isEmpty, value != s, out.count < 5,
                  !out.contains(where: { $0.value == value }) else { return }
            out.append(AutoDecode(label: label, value: value))
        }
        func readable(_ t: String) -> Bool {
            guard !t.isEmpty else { return false }
            let printable = t.unicodeScalars.filter { $0.isASCII && ($0.value >= 32 && $0.value < 127 || $0.value == 10 || $0.value == 13 || $0.value == 9) }.count
            return Double(printable) / Double(t.unicodeScalars.count) > 0.85
        }
        // JWT: three base64url parts, first two decode to JSON.
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 3,
           let hd = NativeForensics.base64URLDecode(String(parts[0])),
           let pd = NativeForensics.base64URLDecode(String(parts[1])),
           let ht = String(data: hd, encoding: .utf8), ht.hasPrefix("{"),
           let pt = String(data: pd, encoding: .utf8), pt.hasPrefix("{") {
            add("JWT header", prettyJSON(ht))
            add("JWT payload", prettyJSON(pt))
            return out
        }
        // Whole string as base64 / base64url.
        if let d = dataFromBase64(s), let t = String(data: d, encoding: .utf8), readable(t) {
            add("Base64", t)
        }
        // Whole string as hex.
        if let d = dataFromHex(s), let t = String(data: d, encoding: .utf8), readable(t) {
            add("Hex", t)
        }
        // URL percent-encoding.
        if s.contains("%"), let t = s.removingPercentEncoding, t != s, readable(t) {
            add("URL-decode", t)
        }
        // Tokens inside the string: base64-ish and hex runs.
        let ns = s as NSString
        if let re = try? NSRegularExpression(pattern: "[A-Za-z0-9+/=_\\-]{20,}") {
            for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
                let token = ns.substring(with: m.range)
                if let d = dataFromBase64(token), let t = String(data: d, encoding: .utf8), readable(t), t != token {
                    add("Base64 di dalam teks", t)
                }
                if out.count >= 5 { break }
            }
        }
        if let re = try? NSRegularExpression(pattern: "\\b[0-9a-fA-F]{16,}\\b") {
            for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
                let token = ns.substring(with: m.range)
                if let d = dataFromHex(token), let t = String(data: d, encoding: .utf8), readable(t), t != token {
                    add("Hex di dalam teks", t)
                }
                if out.count >= 5 { break }
            }
        }
        return out
    }

    private static func prettyJSON(_ text: String) -> String {
        guard let d = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let out = String(data: pretty, encoding: .utf8) else { return text }
        return out
    }

    private static func dataFromBase64(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let pad = (4 - t.count % 4) % 4
        t += String(repeating: "=", count: pad)
        guard t.count >= 16, t.count % 4 == 0 else { return nil }
        return Data(base64Encoded: t)
    }

    private static func dataFromHex(_ s: String) -> Data? {
        guard s.count >= 16, s.count % 2 == 0, s.allSatisfy({ $0.isHexDigit }) else { return nil }
        var data = Data()
        var idx = s.startIndex
        while idx < s.endIndex {
            let next = s.index(idx, offsetBy: 2)
            guard let byte = UInt8(s[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }
}

