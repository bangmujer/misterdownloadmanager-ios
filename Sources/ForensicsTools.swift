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
                if !atLineStart, let prev = out.last, let pc = prev.last {
                    if pc.isLetter || pc.isNumber || prev == "_" || prev == "$" || prev == "'" || prev == "\"" || prev == ")" || prev == "]" {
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

@MainActor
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

/// Generate a standalone PHP script (curl) that replays a recorded
/// request and prints the response — the PHP twin of CurlBuilder (v1.0.99).
enum PHPScriptBuilder {
    static func phpStr(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    static func script(for event: ForensicEvent) -> String {
        var lines: [String] = []
        lines.append("<?php")
        lines.append("// Dibuat oleh Mister Download Manager — replay request yang terekam.")
        lines.append("// AWAS: script ini bisa berisi kredensial/sesi lu sendiri. Simpan baik-baik.")
        lines.append("$ch = curl_init(" + phpStr(event.url) + ");")
        lines.append("curl_setopt($ch, CURLOPT_RETURNTRANSFER, true);")
        let method = event.method.isEmpty ? "GET" : event.method.uppercased()
        if method != "GET" {
            lines.append("curl_setopt($ch, CURLOPT_CUSTOMREQUEST, " + phpStr(method) + ");")
        }
        let headers = event.reqHeaders.sorted(by: { $0.key < $1.key }).filter { $0.key.lowercased() != "host" && $0.key.lowercased() != "content-length" }
        if !headers.isEmpty {
            lines.append("curl_setopt($ch, CURLOPT_HTTPHEADER, [")
            for (k, v) in headers { lines.append("  " + phpStr(k + ": " + v) + ",") }
            lines.append("]);")
        }
        if !event.reqBody.isEmpty {
            lines.append("curl_setopt($ch, CURLOPT_POSTFIELDS, " + phpStr(event.reqBody) + ");")
        }
        lines.append("$response = curl_exec($ch);")
        lines.append("$status = curl_getinfo($ch, CURLINFO_HTTP_CODE);")
        lines.append("curl_close($ch);")
        lines.append("echo \"HTTP $status\\n\";")
        lines.append("echo $response;")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Standalone token-generation scripts (PHP + Python) built from a
/// recorded token recipe — HMAC re-sign, JWT re-sign, or replay of the
/// server-issued token request (v1.0.99). Python scripts use only the
/// standard library (urllib / hmac / hashlib) — no extra installs.
enum TokenScriptBuilder {
    private static func pyStr(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    private static func normAlgo(_ a: String) -> String {
        let n = a.lowercased().replacingOccurrences(of: "-", with: "")
        return ["sha1", "sha256", "sha512", "md5"].contains(n) ? n : "sha1"
    }

    private static func jwtHash(_ alg: String) -> String {
        switch alg.uppercased() {
        case "HS384": return "sha384"
        case "HS512": return "sha512"
        default: return "sha256"
        }
    }

    private static func keyOrPlaceholder(_ key: String) -> String {
        key.isEmpty ? "MASUKKAN_KUNCI_DI_SINI" : key
    }

    // MARK: HMAC re-sign

    static func phpHMAC(key: String, algo: String, template: String, tokenName: String) -> String {
        let a = normAlgo(algo)
        var lines: [String] = []
        lines.append("<?php")
        lines.append("// Generate token " + tokenName + " (HMAC-" + a.uppercased() + ") — dibuat oleh Mister Download Manager.")
        lines.append("// Pesan di-template dari rekaman; <timestamp>/<uuid>/<acak-hex> diganti nilai baru tiap jalan.")
        if key.isEmpty { lines.append("// Kunci tidak tertangkap — isi $key dengan kunci dari event Kunci / bundle JS.") }
        lines.append("$key = " + PHPScriptBuilder.phpStr(keyOrPlaceholder(key)) + ";")
        lines.append("$template = " + PHPScriptBuilder.phpStr(template) + ";")
        lines.append("$msg = $template;")
        lines.append("$msg = str_replace('<timestamp>', (string)time(), $msg);")
        lines.append("$msg = str_replace('<uuid>', sprintf('%04x%04x-%04x-%04x-%04x-%04x%04x%04x', mt_rand(0, 0xffff), mt_rand(0, 0xffff), mt_rand(0, 0xffff), mt_rand(0, 0x0fff) | 0x4000, mt_rand(0, 0x3fff) | 0x8000, mt_rand(0, 0xffff), mt_rand(0, 0xffff), mt_rand(0, 0xffff)), $msg);")
        lines.append("$msg = str_replace('<acak-hex>', bin2hex(random_bytes(16)), $msg);")
        lines.append("$token = hash_hmac('" + a + "', $msg, $key);")
        lines.append("echo $token . \"\\n\";")
        return lines.joined(separator: "\n") + "\n"
    }

    static func pythonHMAC(key: String, algo: String, template: String, tokenName: String) -> String {
        let a = normAlgo(algo)
        var lines: [String] = []
        lines.append("#!/usr/bin/env python3")
        lines.append("# Generate token " + tokenName + " (HMAC-" + a.uppercased() + ") — dibuat oleh Mister Download Manager.")
        lines.append("# Pesan di-template dari rekaman; <timestamp>/<uuid>/<acak-hex> diganti nilai baru tiap jalan.")
        if key.isEmpty { lines.append("# Kunci tidak tertangkap — isi KEY dengan kunci dari event Kunci / bundle JS.") }
        lines.append("import hashlib, hmac, secrets, time, uuid")
        lines.append("KEY = " + pyStr(keyOrPlaceholder(key)))
        lines.append("TEMPLATE = " + pyStr(template))
        lines.append("msg = TEMPLATE.replace('<timestamp>', str(int(time.time())))")
        lines.append("msg = msg.replace('<uuid>', str(uuid.uuid4()))")
        lines.append("msg = msg.replace('<acak-hex>', secrets.token_hex(16))")
        lines.append("token = hmac.new(KEY.encode(), msg.encode(), hashlib." + a + ").hexdigest()")
        lines.append("print(token)")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: JWT re-sign (HMAC algs)

    static func phpJWT(key: String, alg: String, tokenName: String) -> String {
        let h = jwtHash(alg)
        var lines: [String] = []
        lines.append("<?php")
        lines.append("// Generate JWT " + tokenName + " (" + alg + ") — dibuat oleh Mister Download Manager.")
        lines.append("// Payload contoh: iat sekarang + exp 1 jam. Sesuaikan isinya dengan kebutuhan lu.")
        if !alg.uppercased().hasPrefix("HS") { lines.append("// Catatan: alg ini bukan HMAC — ganti penandatanganan dengan kunci privat (openssl).") }
        if key.isEmpty { lines.append("// Kunci tidak tertangkap — isi $key dengan kunci penanda tangan.") }
        lines.append("$key = " + PHPScriptBuilder.phpStr(keyOrPlaceholder(key)) + ";")
        lines.append("function b64url($d) { return rtrim(strtr(base64_encode($d), '+/', '-_'), '='); }")
        lines.append("$header = ['alg' => '" + alg + "', 'typ' => 'JWT'];")
        lines.append("$payload = ['iat' => time(), 'exp' => time() + 3600];")
        lines.append("$h = b64url(json_encode($header));")
        lines.append("$p = b64url(json_encode($payload));")
        lines.append("$sig = b64url(hash_hmac('" + h + "', $h . '.' . $p, $key, true));")
        lines.append("echo $h . '.' . $p . '.' . $sig . \"\\n\";")
        return lines.joined(separator: "\n") + "\n"
    }

    static func pythonJWT(key: String, alg: String, tokenName: String) -> String {
        let h = jwtHash(alg)
        var lines: [String] = []
        lines.append("#!/usr/bin/env python3")
        lines.append("# Generate JWT " + tokenName + " (" + alg + ") — dibuat oleh Mister Download Manager.")
        lines.append("# Payload contoh: iat sekarang + exp 1 jam. Sesuaikan isinya dengan kebutuhan lu.")
        if !alg.uppercased().hasPrefix("HS") { lines.append("# Catatan: alg ini bukan HMAC — ganti penandatanganan dengan kunci privat.") }
        if key.isEmpty { lines.append("# Kunci tidak tertangkap — isi KEY dengan kunci penanda tangan.") }
        lines.append("import base64, hashlib, hmac, json, time")
        lines.append("KEY = " + pyStr(keyOrPlaceholder(key)))
        lines.append("def b64url(data: bytes) -> str:")
        lines.append("    return base64.urlsafe_b64encode(data).rstrip(b'=').decode()")
        lines.append("header = {\"alg\": \"" + alg + "\", \"typ\": \"JWT\"}")
        lines.append("payload = {\"iat\": int(time.time()), \"exp\": int(time.time()) + 3600}")
        lines.append("h = b64url(json.dumps(header, separators=(',', ':')).encode())")
        lines.append("p = b64url(json.dumps(payload, separators=(',', ':')).encode())")
        lines.append("sig = b64url(hmac.new(KEY.encode(), (h + '.' + p).encode(), hashlib." + h + ").digest())")
        lines.append("print(h + '.' + p + '.' + sig)")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Replay of the issuing request (server-issued tokens)

    static func phpReplay(event: ForensicEvent, tokenName: String) -> String {
        var script = PHPScriptBuilder.script(for: event)
        if !tokenName.hasPrefix("Cookie") {
            script += "$data = json_decode($response, true);\n"
            script += "if (is_array($data) && isset($data[" + PHPScriptBuilder.phpStr(tokenName) + "])) { echo \"TOKEN: \" . $data[" + PHPScriptBuilder.phpStr(tokenName) + "] . \"\\n\"; }\n"
        }
        return script
    }

    static func pythonReplay(event: ForensicEvent, tokenName: String) -> String {
        let method = event.method.isEmpty ? "GET" : event.method.uppercased()
        var lines: [String] = []
        lines.append("#!/usr/bin/env python3")
        lines.append("# Replay request penerbit token " + tokenName + " — dibuat oleh Mister Download Manager.")
        lines.append("# AWAS: script ini bisa berisi kredensial/sesi lu sendiri. Simpan baik-baik.")
        lines.append("import json, urllib.request")
        lines.append("url = " + pyStr(event.url))
        let headers = event.reqHeaders.sorted(by: { $0.key < $1.key }).filter { $0.key.lowercased() != "host" && $0.key.lowercased() != "content-length" }
        lines.append("headers = {")
        for (k, v) in headers { lines.append("    " + pyStr(k) + ": " + pyStr(v) + ",") }
        lines.append("}")
        if event.reqBody.isEmpty {
            lines.append("data = None")
        } else {
            lines.append("data = " + pyStr(event.reqBody) + ".encode()")
        }
        lines.append("req = urllib.request.Request(url, data=data, headers=headers, method=" + pyStr(method) + ")")
        lines.append("with urllib.request.urlopen(req) as r:")
        lines.append("    body = r.read().decode()")
        lines.append("    print(body)")
        lines.append("    try:")
        lines.append("        parsed = json.loads(body)")
        lines.append("        if isinstance(parsed, dict) and " + pyStr(tokenName) + " in parsed:")
        lines.append("            print('TOKEN:', parsed[" + pyStr(tokenName) + "])")
        lines.append("    except Exception:")
        lines.append("        pass")
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - 11. Generator koleksi & script (v1.0.99)

/// Postman collection v2.1 from recorded endpoints.
enum PostmanCollectionBuilder {
    static func collection(from endpoints: [ApiEndpoint], host: String) -> String {
        var items: [[String: Any]] = []
        for e in endpoints {
            var query: [[String: String]] = []
            for q in e.queryNames { query.append(["key": q, "value": ""]) }
            let req: [String: Any] = [
                "method": e.method,
                "url": ["raw": e.baseURL, "protocol": "https", "host": [URL(string: e.baseURL)?.host ?? ""], "path": [URL(string: e.baseURL)?.path ?? ""], "query": query]
            ]
            items.append(["name": e.method + " " + (URL(string: e.baseURL)?.path ?? e.baseURL), "request": req])
        }
        let col: [String: Any] = [
            "info": ["name": "MDM — " + host, "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"],
            "item": items
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: col, options: [.prettyPrinted, .sortedKeys]) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

/// OpenAPI 3.0 inference from recorded endpoints (paths + query params).
enum OpenAPIBuilder {
    static func spec(from endpoints: [ApiEndpoint], host: String) -> String {
        var paths: [String: Any] = [:]
        for e in endpoints {
            guard let url = URL(string: e.baseURL) else { continue }
            var params: [[String: Any]] = []
            for q in e.queryNames {
                params.append(["name": q, "in": "query", "required": false, "schema": ["type": "string"]])
            }
            let op: [String: Any] = ["responses": ["200": ["description": "OK"]], "parameters": params]
            var existing = paths[url.path] as? [String: Any] ?? [:]
            existing[e.method.lowercased()] = op
            paths[url.path] = existing
        }
        let spec: [String: Any] = [
            "openapi": "3.0.0",
            "info": ["title": "MDM — " + host, "version": "1.0.0"],
            "servers": [["url": "https://" + host]],
            "paths": paths
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: spec, options: [.prettyPrinted, .sortedKeys]) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

/// Download scripts for a media URL: direct file (curl), HLS playlist
/// (ffmpeg), or a YouTube watch URL (yt-dlp). Returns (.sh, .php).
enum DownloadScriptBuilder {
    static func scripts(for mediaURL: String, headers: [String: String]) -> (sh: String, php: String) {
        let lower = mediaURL.lowercased()
        var shLines: [String] = ["#!/bin/sh", "# Download script — dibuat oleh Mister Download Manager.", "# Jalankan: sh download.sh"]
        var phpLines: [String] = ["<?php", "// Download script — dibuat oleh Mister Download Manager."]
        if lower.contains("youtube.com/watch") || lower.contains("youtu.be/") {
            shLines.append("yt-dlp " + "'" + mediaURL.replacingOccurrences(of: "'", with: "'\\''") + "'")
            shLines.append("# Butuh yt-dlp terinstal: pip install yt-dlp")
            phpLines.append("// Video YouTube — pakai yt-dlp (tidak ada cara curl langsung yang stabil):")
            phpLines.append("// shell_exec('yt-dlp ' . escapeshellarg('" + mediaURL + "'));")
            phpLines.append("echo \"Pakai yt-dlp: yt-dlp '" + mediaURL + "'\\n\";")
        } else if lower.contains(".m3u8") {
            let out = "video.mp4"
            shLines.append("ffmpeg -i '" + mediaURL + "' -c copy '" + out + "'")
            shLines.append("# Kalau stream butuh cookie/header, tambahkan: -headers \"Cookie: ...\" sebelum -i")
            phpLines.append("$url = '" + mediaURL + "';")
            phpLines.append("$out = '" + out + "';")
            phpLines.append("// HLS butuh ffmpeg — panggil dari PHP:")
            phpLines.append("shell_exec('ffmpeg -i ' . escapeshellarg($url) . ' -c copy ' . escapeshellarg($out));")
            phpLines.append("echo \"Selesai: $out\\n\";")
        } else {
            let fileName = URL(string: mediaURL)?.lastPathComponent ?? "file"
            var curl = "curl -L " + "'" + mediaURL + "'"
            for (k, v) in headers.sorted(by: { $0.key < $1.key }) where k.lowercased() != "host" {
                curl += " -H '" + k + ": " + v + "'"
            }
            curl += " -o '" + fileName + "'"
            shLines.append(curl)
            phpLines.append("$ch = curl_init('" + mediaURL + "');")
            phpLines.append("curl_setopt($ch, CURLOPT_RETURNTRANSFER, true);")
            phpLines.append("curl_setopt($ch, CURLOPT_FOLLOWLOCATION, true);")
            if !headers.isEmpty {
                phpLines.append("curl_setopt($ch, CURLOPT_HTTPHEADER, [")
                for (k, v) in headers.sorted(by: { $0.key < $1.key }) where k.lowercased() != "host" {
                    phpLines.append("  '" + k + ": " + v + "',")
                }
                phpLines.append("]);")
            }
            phpLines.append("$data = curl_exec($ch);")
            phpLines.append("curl_close($ch);")
            phpLines.append("file_put_contents('" + fileName + "', $data);")
            phpLines.append("echo \"Tersimpan: " + fileName + "\\n\";")
        }
        return (shLines.joined(separator: "\n") + "\n", phpLines.joined(separator: "\n") + "\n")
    }
}

/// Userscript (.user.js) generated from a recording: replays the recorded
/// API requests in order on matching pages, with the HMAC recipe as comments.
enum UserscriptGenerator {
    static func script(host: String, events: [ForensicEvent]) -> String {
        var lines: [String] = []
        lines.append("// ==UserScript==")
        lines.append("// @name         MDM Replay — " + host)
        lines.append("// @namespace    misterdownloadmanager")
        lines.append("// @version      1.0")
        lines.append("// @description  Replay rekaman " + host + " — dibuat oleh Mister Download Manager")
        lines.append("// @match        *://" + host + "/*")
        lines.append("// @grant        none")
        lines.append("// ==/UserScript==")
        lines.append("(function() {")
        lines.append("  'use strict';")
        let requests = events.filter { $0.kind == .request }.prefix(20)
        let hmacs = events.filter { $0.kind == .hmac }
        if !hmacs.isEmpty {
            lines.append("  // Token HMAC yang terekam di halaman ini:")
            for h in hmacs.prefix(5) {
                let (template, _) = WebForensics.templateMessage(h.message)
                lines.append("  // " + (h.hash.isEmpty ? "HMAC" : "HMAC-" + h.hash) + ": " + template)
            }
            lines.append("  // (tanda-tangan ulang butuh kunci + pesan di atas — lihat resep token di app)")
        }
        lines.append("  async function replay() {")
        for e in requests {
            let method = e.method.isEmpty ? "GET" : e.method.uppercased()
            lines.append("    try {")
            lines.append("      const r" + String(e.id.uuidString.prefix(8)) + " = await fetch(" + jsStr(e.url) + ", { method: '" + method + "'" + (e.reqBody.isEmpty ? "" : ", body: " + jsStr(e.reqBody)) + " });")
            lines.append("      console.log('[MDM replay] " + method + " " + e.url + " -> ' + r" + String(e.id.uuidString.prefix(8)) + ".status);")
            lines.append("    } catch (err) { console.log('[MDM replay] gagal: " + e.url + "', err); }")
        }
        lines.append("  }")
        lines.append("  replay();")
        lines.append("})();")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func jsStr(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }
}

/// Security-sink scanner (v1.0.99): dangerous sinks + tainted sources in JS.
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

// MARK: - 8. Pemindai secret di JS (v1.0.98)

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

// MARK: - 9. Auto-decode (v1.0.98)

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
           let hd = WebForensics.base64URLDecode(String(parts[0])),
           let pd = WebForensics.base64URLDecode(String(parts[1])),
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

// MARK: - 10. Peta panggilan / call graph (v1.0.98)

struct CallGraphNode: Identifiable {
    var id: String
    var label: String
    var detail: String
    var count: Int
}

struct CallGraphEdge: Identifiable {
    var id: String { from + "->" + to }
    var from: String
    var to: String
    var count: Int
}

struct CallGraphData {
    var scripts: [CallGraphNode]
    var endpoints: [CallGraphNode]
    var edges: [CallGraphEdge]
}

enum CallGraph {
    /// Builds a bipartite call graph from recorded requests: the caller
    /// script (first stack frame's file, or "(halaman)" when the stack is
    /// missing) on the left, the endpoint it called on the right.
    static func build(from events: [ForensicEvent], maxNodes: Int = 30) -> CallGraphData {
        var scriptCounts: [String: Int] = [:]
        var endpointCounts: [String: Int] = [:]
        var edgeCounts: [String: [String: Int]] = [:]
        let urlRe = try? NSRegularExpression(pattern: "https?://[^\\s\\)\"']+")
        for e in events where e.kind == .request {
            guard let url = URL(string: e.url), let host = url.host else { continue }
            let endpoint = e.method.uppercased() + " " + host + url.path
            var caller = "(halaman)"
            if let first = e.stack.split(separator: "\n").first {
                let line = String(first)
                if let re = urlRe, let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
                    let found = (line as NSString).substring(with: m.range)
                    if let u = URL(string: found) {
                        let last = u.lastPathComponent
                        caller = last.isEmpty ? (u.host ?? found) : last
                    } else { caller = found }
                }
            }
            scriptCounts[caller, default: 0] += 1
            endpointCounts[endpoint, default: 0] += 1
            edgeCounts[caller, default: [:]][endpoint, default: 0] += 1
        }
        let scripts = scriptCounts.sorted { $0.value > $1.value }.prefix(maxNodes).map {
            CallGraphNode(id: $0.key, label: $0.key, detail: "\($0.value)x panggilan", count: $0.value)
        }
        let endpoints = endpointCounts.sorted { $0.value > $1.value }.prefix(maxNodes).map {
            CallGraphNode(id: $0.key, label: $0.key, detail: "\($0.value)x dipanggil", count: $0.value)
        }
        var edges: [CallGraphEdge] = []
        for (from, tos) in edgeCounts {
            for (to, count) in tos { edges.append(CallGraphEdge(from: from, to: to, count: count)) }
        }
        edges.sort { $0.count > $1.count }
        return CallGraphData(scripts: scripts, endpoints: endpoints, edges: edges)
    }
}
