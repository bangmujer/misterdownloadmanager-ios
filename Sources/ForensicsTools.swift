import SwiftUI
import Foundation

// MARK: - Forensics toolkit (v1.0.96)
//
// The seven reverse-engineering tools that complete the v1.0.95 recorder:
// 1. Copy as cURL — any DevTools network entry becomes a curl command.
// 2. Export HAR — the whole network log as a .har file (opens in Chrome
//    DevTools on a computer).
// 3. Rapikan JS — a brace-aware JS beautifier (JSBeautifier), used in
//    DevTools on JS responses and in "Unduh Source Web" (toggle).
// 4. Ekstrak endpoint API — the endpoints a page actually called, one tap
//    to send one to the API Tester.
// 5. Logger WebSocket — WebSocket frames, in and out (hook in
//    WebForensics.hookScript, kind .ws).
// 6. Ekspor storage — cookies + localStorage + sessionStorage as JSON.
// 7. Simpan response — any network response body straight to Downloads.
//
// The beautifier is a direct port of the algorithm verified in
// ~/workspace/mdm-tests/beautify.js (21/21 checks: tricky snippets match
// exactly, minified jQuery beautifies to valid, parseable, idempotent
// output). It is safe by construction: strings, template literals,
// comments and regex literals are copied verbatim and never reflowed.

// MARK: - 1. Copy as cURL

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

    static func command(for entry: DevNetworkEntry) -> String {
        command(method: entry.method, url: entry.url, headers: entry.requestHeaders, body: entry.requestBody)
    }

    static func command(for event: ForensicEvent) -> String {
        command(method: event.method, url: event.url, headers: event.reqHeaders, body: event.reqBody)
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "'", with: "'\\''")
    }
}

// MARK: - 2. Export HAR

enum HARBuilder {
    struct Log: Encodable {
        var version = "1.2"
        var creator: Creator
        var entries: [Entry]
        struct Creator: Encodable { var name = "Mister Download Manager"; var version = "1.0.96" }
        struct Entry: Encodable {
            var startedDateTime: String
            var time: Int
            var request: Request
            var response: Response
            struct Request: Encodable {
                var method: String
                var url: String
                var headers: [Pair]
                var queryString: [Pair]
                var bodySize: Int
                var postData: PostData?
                struct PostData: Encodable { var mimeType: String; var text: String }
            }
            struct Response: Encodable {
                var status: Int
                var headers: [Pair]
                var content: Content
                struct Content: Encodable { var mimeType: String; var text: String; var size: Int }
            }
            struct Pair: Encodable { var name: String; var value: String }
        }
    }

    static func build(entries: [DevNetworkEntry]) -> Data? {
        let iso = ISO8601DateFormatter()
        let logEntries = entries.map { e -> Log.Entry in
            let query = (URLComponents(string: e.url)?.queryItems ?? []).map {
                Log.Entry.Pair(name: $0.name, value: $0.value ?? "")
            }
            let post: Log.Entry.Request.PostData? = e.requestBody.isEmpty ? nil :
                .init(mimeType: e.requestHeaders.first(where: { $0.key.lowercased() == "content-type" })?.value ?? "", text: e.requestBody)
            return Log.Entry(
                startedDateTime: iso.string(from: e.time),
                time: e.durationMs,
                request: .init(method: e.method, url: e.url,
                               headers: e.requestHeaders.map { .init(name: $0.key, value: $0.value) },
                               queryString: query, bodySize: e.requestBody.utf8.count, postData: post),
                response: .init(status: e.status,
                                headers: e.responseHeaders.map { .init(name: $0.key, value: $0.value) },
                                content: .init(mimeType: e.mimeType, text: e.responseBody, size: e.responseBody.utf8.count)))
        }
        let log = Log(creator: .init(), entries: logEntries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(["log": log])
    }

    static func export(entries: [DevNetworkEntry], host: String) -> URL? {
        guard let data = build(entries: entries) else { return nil }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        let name = "Network-" + host.replacingOccurrences(of: ".", with: "-") + "-" + f.string(from: Date()) + ".har"
        let url = DownloadStore.downloadsDirectory().appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: DownloadStore.downloadsDirectory(), withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        } catch { return nil }
    }
}

// MARK: - 3. Rapikan JS

enum JSBeautifier {
    static func beautify(_ src: String, indent: String = "  ") -> String {
        let chars = Array(src)
        let n = chars.count
        var out: [String] = []
        var depth = 0, paren = 0, bracket = 0
        var atLineStart = true
        var i = 0
        var lastSig: Character? = nil
        var lastWord = ""

        func isIdChar(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "_" || c == "$"
        }
        func pushIndent() { for _ in 0..<depth { out.append(indent) } }
        func newline() {
            if out.isEmpty || out.last == "\n" { return }
            out.append("\n")
            atLineStart = true
        }
        func unnewline() {
            if atLineStart, out.last == "\n" { out.removeLast(); atLineStart = false }
        }
        func emit(_ c: Character) {
            if atLineStart { pushIndent(); atLineStart = false }
            out.append(String(c))
        }
        func emitStr(_ s: String) { for c in s { emit(c) } }
        func emitSpaceIfNeeded() {
            if atLineStart { return }
            if let prev = out.last, prev != " ", prev != "\n", prev != "(", prev != "[" { emit(" ") }
        }

        let regexKeywords: Set<String> = ["return", "typeof", "case", "delete", "void", "in", "of", "instanceof", "new", "throw", "else", "do", "yield", "await"]
        let parenSpaceKeywords: Set<String> = ["if", "for", "while", "switch", "catch", "with", "return"]
        func slashIsRegex() -> Bool {
            if let s = lastSig, "=(:,[!&|?{};".contains(s) { return true }
            if lastSig == nil { return true }
            return regexKeywords.contains(lastWord)
        }
        let operators = ["===", "!==", ">>>", "...", "**=", "<<=", ">>=", "&&=", "||=", "??=", "=>", "==", "!=", "<=", ">=", "&&", "||", "??", "?.", "++", "--", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<", ">>", "**", "=", ">", "<", "+", "-", "*", "/", "%", "&", "|", "^", "!", "~"]
        func matchOperator() -> String? {
            for op in operators {
                let oc = Array(op)
                guard i + oc.count <= n else { continue }
                if Array(chars[i..<i + oc.count]) == oc { return op }
            }
            return nil
        }
        func isUnaryContext() -> Bool {
            if lastSig == nil { return true }
            if let s = lastSig, "(,=:[{;?".contains(s) { return true }
            if regexKeywords.contains(lastWord) { return true }
            if let s = lastSig, "+-*/%<>=!&|^~".contains(s) { return true }
            return false
        }
        func emitOperator(_ op: String) {
            let noSpace = op == "++" || op == "--" || op == "." || op == "?."
            let unary = (op == "!" || op == "~" || op == "-" || op == "+") && isUnaryContext()
            if !noSpace && !unary && !atLineStart {
                if let prev = out.last, prev != " ", prev != "\n", prev != "(", prev != "[" { emit(" ") }
            }
            emitStr(op)
            if !noSpace && !unary { emit(" ") }
            lastSig = op.last
            lastWord = ""
        }
        func restStartsWithKeyword(_ words: [String]) -> Bool {
            var j = i
            while j < n && (chars[j] == " " || chars[j] == "\t" || chars[j] == "\n" || chars[j] == "\r") { j += 1 }
            for w in words {
                let wc = Array(w)
                guard j + wc.count <= n, Array(chars[j..<j + wc.count]) == wc else { continue }
                let after = j + wc.count
                if after >= n || !isIdChar(chars[after]) { return true }
            }
            return false
        }

        while i < n {
            let c = chars[i]
            if c == " " || c == "\t" || c == "\n" || c == "\r" { i += 1; continue }
            if c == "/", i + 1 < n, chars[i + 1] == "/" {
                var j = i
                while j < n && chars[j] != "\n" { j += 1 }
                emitStr(String(chars[i..<j]))
                newline()
                i = j
                lastSig = "/"; lastWord = ""
                continue
            }
            if c == "/", i + 1 < n, chars[i + 1] == "*" {
                var j = i + 2
                var end = -1
                while j + 1 < n {
                    if chars[j] == "*" && chars[j + 1] == "/" { end = j; break }
                    j += 1
                }
                let stop = end == -1 ? n : end + 2
                emitStr(String(chars[i..<stop]))
                i = stop
                lastSig = "/"; lastWord = ""
                continue
            }
            if c == "'" || c == "\"" {
                let q = c
                var j = i + 1
                while j < n {
                    if chars[j] == "\\" { j += 2; continue }
                    if chars[j] == q { break }
                    j += 1
                }
                let stop = min(j + 1, n)
                emitStr(String(chars[i..<stop]))
                i = stop
                lastSig = q; lastWord = ""
                continue
            }
            if c == "`" {
                var j = i + 1
                while j < n {
                    if chars[j] == "\\" { j += 2; continue }
                    if chars[j] == "`" { break }
                    j += 1
                }
                let stop = min(j + 1, n)
                emitStr(String(chars[i..<stop]))
                i = stop
                lastSig = "`"; lastWord = ""
                continue
            }
            if c == "/", slashIsRegex() {
                var j = i + 1
                var inClass = false
                while j < n {
                    let r = chars[j]
                    if r == "\\" { j += 2; continue }
                    if r == "[" { inClass = true }
                    if r == "]" { inClass = false }
                    if r == "/", !inClass { break }
                    if r == "\n" { break }
                    j += 1
                }
                var k = j + 1
                while k < n && isIdChar(chars[k]) { k += 1 }
                emitStr(String(chars[i..<k]))
                i = k
                lastSig = "/"; lastWord = ""
                continue
            }
            if isIdChar(c) {
                var j = i
                while j < n && isIdChar(chars[j]) { j += 1 }
                let word = String(chars[i..<j])
                if !atLineStart, let prev = out.last {
                    if prev.isLetter || prev.isNumber || prev == "_" || prev == "$" || prev == "'" || prev == "\"" || prev == ")" || prev == "]" {
                        emit(" ")
                    }
                }
                emitStr(word)
                lastWord = word
                lastSig = word.last
                i = j
                continue
            }
            if c == "{" {
                if !atLineStart {
                    if let prev = out.last, prev != " ", prev != "\n", prev != "(", prev != "[", prev != "{" { emit(" ") }
                }
                emit("{")
                depth += 1
                newline()
                lastSig = "{"; lastWord = ""
                i += 1
                continue
            }
            if c == "}" {
                depth = max(0, depth - 1)
                if !atLineStart { newline() }
                emit("}")
                lastSig = "}"; lastWord = ""
                i += 1
                if restStartsWithKeyword(["else", "catch", "finally", "while"]) { emit(" ") }
                else { newline() }
                continue
            }
            if c == ";" {
                unnewline()
                emit(";")
                lastSig = ";"; lastWord = ""
                i += 1
                if paren == 0 { newline() } else { emit(" ") }
                continue
            }
            if c == "(" {
                if parenSpaceKeywords.contains(lastWord) { emit(" ") }
                paren += 1
                emit("(")
                lastSig = "("; lastWord = ""
                i += 1
                continue
            }
            if c == ")" {
                paren = max(0, paren - 1)
                emit(")")
                lastSig = ")"; lastWord = ""
                i += 1
                continue
            }
            if c == "[" {
                bracket += 1
                emit("[")
                lastSig = "["; lastWord = ""
                i += 1
                continue
            }
            if c == "]" {
                bracket = max(0, bracket - 1)
                emit("]")
                lastSig = "]"; lastWord = ""
                i += 1
                continue
            }
            if c == "," {
                unnewline()
                emit(",")
                emit(" ")
                lastSig = ","; lastWord = ""
                i += 1
                continue
            }
            if c == ":" {
                emit(":")
                emit(" ")
                lastSig = ":"; lastWord = ""
                i += 1
                continue
            }
            if c == "?" {
                if !atLineStart { emit(" ") }
                emit("?")
                emit(" ")
                lastSig = "?"; lastWord = ""
                i += 1
                continue
            }
            if let op = matchOperator() {
                emitOperator(op)
                i += op.count
                continue
            }
            if c == "." {
                emit(".")
                lastSig = "."; lastWord = ""
                i += 1
                continue
            }
            emit(c)
            lastSig = c; lastWord = ""
            i += 1
        }
        var result = out.joined()
        while result.hasSuffix("\n\n") { result.removeLast() }
        if !result.hasSuffix("\n") { result += "\n" }
        return result
    }
}

// MARK: - 4. Ekstrak endpoint API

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

    /// Saves the endpoint as a request in the API Tester (the store file
    /// is shared — the API Tester loads it when it opens). Main actor:
    /// ApiTesterStore is @MainActor.
    @MainActor
    static func sendToApiTester(_ endpoint: ApiEndpoint) -> ApiRequest {
        let store = ApiTesterStore()
        var req = ApiRequest.fresh(number: store.nextNumber)
        req.name = endpoint.method + " " + (URL(string: endpoint.baseURL)?.path ?? endpoint.baseURL)
        req.method = ApiMethod(rawValue: endpoint.method) ?? .get
        req.url = endpoint.baseURL
        req.query = endpoint.queryNames.map { ApiKeyValue(key: $0, value: "") }
        store.upsert(req)
        return req
    }
}

// MARK: - 6. Ekspor storage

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
        let url = DownloadStore.downloadsDirectory().appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: DownloadStore.downloadsDirectory(), withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        } catch { return nil }
    }
}

// MARK: - 7. Simpan response

enum ResponseSaver {
    static func save(entry: DevNetworkEntry) -> URL? {
        guard !entry.responseBody.isEmpty else { return nil }
        let url = URL(string: entry.url)
        let rawName = url?.lastPathComponent ?? "response"
        let clean = DownloadStore.cleanFileName(rawName.isEmpty ? "response" : rawName)
        let ext: String
        switch entry.mimeType.lowercased() {
        case let m where m.contains("json"): ext = "json"
        case let m where m.contains("javascript"): ext = "js"
        case let m where m.contains("css"): ext = "css"
        case let m where m.contains("html"): ext = "html"
        case let m where m.contains("xml"): ext = "xml"
        default: ext = "txt"
        }
        let base = (clean as NSString).deletingPathExtension
        let name = (base.isEmpty ? "response" : base) + "." + ext
        let dest = DownloadStore.downloadsDirectory().appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: DownloadStore.downloadsDirectory(), withIntermediateDirectories: true)
            try Data(entry.responseBody.utf8).write(to: dest)
            return dest
        } catch { return nil }
    }
}
