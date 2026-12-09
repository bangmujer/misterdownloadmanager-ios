import CefSwiftUI
import Foundation
import CryptoKit
import Darwin

// MARK: - Model forensik (salinan verbatim dari Sources/Browser/WebForensics.swift)

enum ForensicEventKind: String, Codable {
    case request, hmac, key, hash, ws, dom, track, sse, eval, wasm, intercept, webrtc, sw, idb, perf, drm, permission, console, storage
}

struct TokenFinding: Identifiable, Codable {
    var id = UUID()
    var kind: String
    var location: String
    var name: String
    var value: String
    var detail: String
    var linkedHMAC: String?
}

struct M3U8Info: Codable {
    var variants: Int
    var segments: Int
    var tokenParams: [String]
    var isMaster: Bool
    var drm: String = ""
    var drmKeyURI: String = ""
    var drmKeyIV: String = ""
}

/// One performance / waterfall snapshot (v1.0.99): navigation timing +
/// up to 200 resource entries, captured by the hook's perfSnapshot().
struct PerfSnapshot: Codable {
    struct Navigation: Codable {
        var url: String = ""
        var start: Int = 0
        var dur: Int = 0
        var dcl: Int = 0
        var load: Int = 0
        var tx: Int = 0
    }
    struct Resource: Codable {
        var name: String = ""
        var type: String = ""
        var start: Int = 0
        var dur: Int = 0
        var tx: Int = 0
        var body: Int = 0
    }
    var navigation: Navigation?
    var resources: [Resource] = []
}

/// Step-by-step recipe for how one token was made (v1.0.99): assembled
/// from the token finding + its linked HMAC event + the key-import event
/// in the same website's recording. Viewable in the app and exportable.
struct TokenRecipe {
    var title: String
    var steps: [String]
    var canRegenerate: Bool
    var key: String = ""
    var algo: String = ""
    var messageTemplate: String = ""
    var markdown: String {
        var md = "# " + title + "\n\n"
        for (i, s) in steps.enumerated() { md += "\(i + 1). " + s + "\n" }
        md += "\n_Dibuat dari rekaman MJR Browser — resep ini hanya berlaku untuk sesi sendiri._\n"
        return md
    }
}

/// One intercept / breakpoint rule (v1.0.98). `match` is a URL substring.
/// mode intercept: the action runs silently on every match. mode
/// breakpoint: the request pauses until the user releases or cancels it.
/// action replaceResponse only applies to fetch (XHR cannot substitute a
/// response); the other actions apply to fetch and XHR.
enum InterceptMode: String, Codable, CaseIterable {
    case intercept, breakpoint
}

enum InterceptAction: String, Codable, CaseIterable {
    case block, replaceURL, setHeader, replaceBody, replaceResponse
}

struct InterceptRule: Identifiable, Codable {
    var id = UUID()
    var name: String
    var match: String
    var mode: InterceptMode = .intercept
    var action: InterceptAction = .block
    var value: String = ""
    var header: String = ""
    var enabled = true

    var modeLabel: String { mode == .intercept ? "Intercept" : "Breakpoint" }
    var actionLabel: String {
        switch action {
        case .block: return "Blokir request"
        case .replaceURL: return "Ganti URL"
        case .setHeader: return "Set header"
        case .replaceBody: return "Ganti body"
        case .replaceResponse: return "Ganti respons"
        }
    }
}

/// Diff between two recordings (baseline vs current): what appeared and
/// what disappeared — endpoints, token values, cookie names, HMAC algos.
struct ForensicDiff {
    var endpointsAdded: [String]
    var endpointsRemoved: [String]
    var tokensAdded: [String]
    var cookiesAdded: [String]
    var hmacAdded: [String]
    // v1.2.52 (item 5): perubahan header/body per endpoint. Hanya kunci
    // endpoint + nama header yang disimpan — nilai tidak pernah dicetak,
    // jadi secret tidak bisa bocor lewat ringkasan diff.
    var headersAdded: [String]
    var headersRemoved: [String]
    var headersChanged: [String]
    var bodiesChanged: [String]

    static func endpointKey(_ e: ForensicEvent) -> String? {
        guard let url = URL(string: e.url), let host = url.host else { return nil }
        return e.method.uppercased() + " " + host + url.path
    }

    static func hashBody(_ s: String) -> String {
        let digest = SHA256.hash(data: Data(s.prefix(20000).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func compute(baseline: [ForensicEvent], current: [ForensicEvent]) -> ForensicDiff {
        func endpoints(_ events: [ForensicEvent]) -> Set<String> {
            Set(events.filter { $0.kind == .request }.compactMap { e -> String? in
                guard let url = URL(string: e.url), let host = url.host else { return nil }
                return e.method.uppercased() + " " + host + url.path
            })
        }
        func tokens(_ events: [ForensicEvent]) -> Set<String> {
            Set(events.flatMap { $0.tokens.map { $0.kind + ": " + $0.name + "=" + String($0.value.prefix(24)) } })
        }
        func cookies(_ events: [ForensicEvent]) -> Set<String> {
            var names = Set<String>()
            for e in events where e.kind == .request {
                for (k, v) in e.resHeaders where k.lowercased() == "set-cookie" {
                    if let name = v.split(separator: "=", maxSplits: 1).first { names.insert(String(name)) }
                }
                if let cookie = e.reqHeaders.first(where: { $0.key.lowercased() == "cookie" })?.value {
                    for part in cookie.split(separator: ";") {
                        if let name = part.split(separator: "=", maxSplits: 1).first { names.insert(String(name).trimmingCharacters(in: .whitespaces)) }
                    }
                }
            }
            return names
        }
        func hmacs(_ events: [ForensicEvent]) -> Set<String> {
            Set(events.filter { $0.kind == .hmac }.map { $0.algo + " " + $0.hash })
        }
        let bE = endpoints(baseline), cE = endpoints(current)
        let bT = tokens(baseline), cT = tokens(current)
        let bC = cookies(baseline), cC = cookies(current)
        let bH = hmacs(baseline), cH = hmacs(current)
        // Header/body per endpoint (event terakhir per kunci yang dipakai).
        func headerMap(_ events: [ForensicEvent]) -> [String: [String: String]] {
            var out: [String: [String: String]] = [:]
            for e in events where e.kind == .request {
                guard let key = Self.endpointKey(e) else { continue }
                var h: [String: String] = [:]
                for (k, v) in e.reqHeaders { h["req." + k.lowercased()] = v }
                for (k, v) in e.resHeaders { h["res." + k.lowercased()] = v }
                out[key] = h
            }
            return out
        }
        func bodyMap(_ events: [ForensicEvent]) -> [String: String] {
            var out: [String: String] = [:]
            for e in events where e.kind == .request {
                guard let key = Self.endpointKey(e) else { continue }
                out[key] = Self.hashBody(e.reqBody) + "|" + Self.hashBody(e.resBody)
            }
            return out
        }
        let bHM = headerMap(baseline), cHM = headerMap(current)
        var hAdd: [String] = [], hRem: [String] = [], hChg: [String] = []
        for key in Set(bHM.keys).union(cHM.keys) {
            let b = bHM[key] ?? [:], c = cHM[key] ?? [:]
            for name in Set(c.keys).subtracting(b.keys) { hAdd.append(key + " — " + name) }
            for name in Set(b.keys).subtracting(c.keys) { hRem.append(key + " — " + name) }
            for name in Set(b.keys).intersection(c.keys) where b[name] != c[name] { hChg.append(key + " — " + name + " (nilai berubah)") }
        }
        let bBM = bodyMap(baseline), cBM = bodyMap(current)
        var bChg: [String] = []
        for key in Set(bBM.keys).intersection(cBM.keys) where bBM[key] != cBM[key] { bChg.append(key) }
        return ForensicDiff(
            endpointsAdded: Array(cE.subtracting(bE)).sorted(),
            endpointsRemoved: Array(bE.subtracting(cE)).sorted(),
            tokensAdded: Array(cT.subtracting(bT)).sorted(),
            cookiesAdded: Array(cC.subtracting(bC)).sorted(),
            hmacAdded: Array(cH.subtracting(bH)).sorted(),
            headersAdded: hAdd.sorted(),
            headersRemoved: hRem.sorted(),
            headersChanged: hChg.sorted(),
            bodiesChanged: bChg.sorted())
    }

    var isEmpty: Bool {
        endpointsAdded.isEmpty && endpointsRemoved.isEmpty && tokensAdded.isEmpty && cookiesAdded.isEmpty && hmacAdded.isEmpty
        && headersAdded.isEmpty && headersRemoved.isEmpty && headersChanged.isEmpty && bodiesChanged.isEmpty
    }
}

struct ForensicEvent: Identifiable, Codable {
    var id = UUID()
    var time = Date()
    var kind: ForensicEventKind
    var method: String = ""
    var url: String = ""
    var status: Int = 0
    var durationMs: Int = 0
    var reqHeaders: [String: String] = [:]
    var reqBody: String = ""
    var resHeaders: [String: String] = [:]
    var resBody: String = ""
    var mimeType: String = ""
    var stack: String = ""
    var algo: String = ""
    var hash: String = ""
    var keyInfo: String = ""
    var message: String = ""
    var hex: String = ""
    var b64: String = ""
    var direction: String = ""
    var bpId: String = ""
    var tokens: [TokenFinding] = []
    var m3u8: M3U8Info?
    var finalURL: String = ""
    var redirected: Bool = false
    var isGraphQL: Bool = false
    var gqlOperation: String = ""
    var isMedia: Bool = false
    var drmKids: [String] = []
    var drmSystem: String = ""
    var drmSession: String = ""
    var drmLicense: Bool = false
    var challengeProto: String = ""
    var frame: String = ""
    var videoState: String = ""
    var perf: PerfSnapshot?
    var screenshot: String = ""
    // v1.2.52 (R2-8): anotasi lokal user — tidak ikut diff/pembanding.
    var flagged: Bool = false
    var note: String = ""
}

// MARK: - Analisis sisi-native (salinan verbatim helper WebForensics)

/// Fungsi analisis murni (Foundation saja) dari `enum WebForensics` di
/// iOS — decode JWT, cari token, parse M3U8/MPD/PSSH, diagnosis DRM,
/// resep token. Tidak ada yang diubah kecuali `WebForensics.` ->
/// `NativeForensics.` dan lokasi file PSSH (supportDir native).
enum NativeForensics {
    static func base64URLDecode(_ s: String) -> Data? {
        var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let pad = (4 - b64.count % 4) % 4
        b64 += String(repeating: "=", count: pad)
        return Data(base64Encoded: b64)
    }

    static func decodeJWT(_ token: String) -> (alg: String, exp: String, iss: String, sub: String, keys: Int)? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let headerData = base64URLDecode(String(parts[0])),
              let payloadData = base64URLDecode(String(parts[1])),
              let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else { return nil }
        let alg = header["alg"] as? String ?? "?"
        let iss = payload["iss"] as? String ?? ""
        let sub = payload["sub"] as? String ?? ""
        var exp = ""
        if let expNum = payload["exp"] as? NSNumber {
            let date = Date(timeIntervalSince1970: expNum.doubleValue)
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm"
            exp = f.string(from: date)
        }
        return (alg, exp, iss, sub, payload.count)
    }

    static func shortToken(_ value: String, limit: Int = 120) -> String {
        value.count > limit ? String(value.prefix(limit)) + "…" : value
    }

    /// Finds tokens in a request: Authorization header, query params,
    /// cookies, and JSON body fields. HMAC linking needs the HMAC events
    /// recorded so far (a sign value that equals a logged HMAC output).
    static func findTokens(in event: ForensicEvent, hmacEvents: [ForensicEvent]) -> [TokenFinding] {
        var out: [TokenFinding] = []
        func classify(_ value: String, location: String, name: String) {
            let v = value.trimmingCharacters(in: .whitespaces)
            guard v.count >= 8 else { return }
            if let jwt = decodeJWT(v) {
                var detail = "JWT · alg " + jwt.alg
                if !jwt.exp.isEmpty { detail += " · exp " + jwt.exp }
                if !jwt.iss.isEmpty { detail += " · iss " + jwt.iss }
                if !jwt.sub.isEmpty { detail += " · sub " + jwt.sub }
                out.append(TokenFinding(kind: "JWT", location: location, name: name, value: shortToken(v), detail: detail))
                return
            }
            let lower = v.lowercased()
            if let match = hmacEvents.first(where: { !$0.hex.isEmpty && $0.hex.lowercased() == lower || !$0.b64.isEmpty && $0.b64 == v }) {
                let caller = match.stack.split(separator: "\n").first.map(String.init) ?? ""
                out.append(TokenFinding(kind: "HMAC", location: location, name: name, value: shortToken(v),
                                        detail: match.algo + (match.hash.isEmpty ? "" : "-" + match.hash) + " · pesan: " + String(match.message.prefix(120)) + (caller.isEmpty ? "" : " · dibuat oleh: " + caller),
                                        linkedHMAC: match.id.uuidString))
                return
            }
            let lname = name.lowercased()
            if lname.contains("sign") || lname == "sig" || lname.contains("signature") {
                out.append(TokenFinding(kind: "Signature", location: location, name: name, value: shortToken(v),
                                        detail: "tanda tangan — HMAC pembuatnya tidak tertangkap (mungkin dibuat server-side atau sebelum rekam dimulai)"))
            } else if lname.contains("token") || lname.contains("auth") {
                out.append(TokenFinding(kind: "Token", location: location, name: name, value: shortToken(v), detail: ""))
            } else if lname.contains("key") {
                out.append(TokenFinding(kind: "API Key", location: location, name: name, value: shortToken(v), detail: ""))
            } else {
                out.append(TokenFinding(kind: "Token", location: location, name: name, value: shortToken(v), detail: ""))
            }
        }
        for (k, v) in event.reqHeaders {
            let lk = k.lowercased()
            if lk == "authorization" {
                if v.lowercased().hasPrefix("bearer ") { classify(String(v.dropFirst(7)), location: "Header: Authorization", name: "Bearer") }
                else if v.lowercased().hasPrefix("basic ") { out.append(TokenFinding(kind: "Basic auth", location: "Header: Authorization", name: "Basic", value: "••••••••", detail: "username:password (base64)")) }
                else { classify(v, location: "Header: Authorization", name: "Authorization") }
            } else if lk == "cookie" {
                for pair in v.split(separator: ";") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    guard kv.count == 2 else { continue }
                    let cname = String(kv[0]).trimmingCharacters(in: .whitespaces)
                    let lc = cname.lowercased()
                    if lc.contains("session") || lc.contains("token") || lc.contains("auth") || lc == "sid" {
                        out.append(TokenFinding(kind: "Session", location: "Cookie", name: cname, value: shortToken(String(kv[1])), detail: ""))
                    }
                }
            }
        }
        if let url = URL(string: event.url), let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for item in items {
                guard let value = item.value, !value.isEmpty else { continue }
                let lname = item.name.lowercased()
                if ["token", "access_token", "id_token", "sign", "signature", "sig", "auth", "api_key", "apikey", "key", "session", "sid", "t", "st", "psign"].contains(lname) {
                    classify(value, location: "Query: " + item.name, name: item.name)
                }
            }
        }
        // Token bocor di URL (item 37): nilai query apa pun — bukan cuma
        // nama parameter yang dikenal — yang bentuknya JWT atau secret
        // panjang. URL dicatat server/proxy/log, jadi token di URL bisa
        // dipakai siapa pun yang melihat log.
        if let url = URL(string: event.url), let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            var seen = Set(out.map { $0.value })
            func looksLikeSecret(_ v: String) -> Bool {
                guard v.count >= 24 else { return false }
                var letters = 0, digits = 0, other = 0
                for ch in v {
                    if ch.isLetter { letters += 1 }
                    else if ch.isNumber { digits += 1 }
                    else if "_-+/=".contains(ch) { continue }
                    else { other += 1 }
                }
                if other > 0 { return false }
                if digits == 0 { return false }
                return letters > 0
            }
            for item in items {
                guard let value = item.value, !value.isEmpty else { continue }
                if seen.contains(shortToken(value)) { continue }
                if let jwt = decodeJWT(value) {
                    var detail = "JWT di URL · alg " + jwt.alg
                    if !jwt.exp.isEmpty { detail += " · exp " + jwt.exp }
                    detail += " — URL tersimpan di log server/proxy, siapa pun yang melihat log bisa memakai token ini"
                    out.append(TokenFinding(kind: "JWT", location: "Query: " + item.name + " (URL)", name: item.name, value: shortToken(value), detail: detail))
                    seen.insert(shortToken(value))
                } else if looksLikeSecret(value) {
                    out.append(TokenFinding(kind: "Token", location: "Query: " + item.name + " (URL)", name: item.name, value: shortToken(value),
                                            detail: "token bocor di URL — URL tersimpan di log server/proxy, siapa pun yang melihat log bisa memakai token ini"))
                    seen.insert(shortToken(value))
                }
            }
            // JWT di segmen path (misal /video/<jwt>/playlist.m3u8).
            for seg in (URL(string: event.url)?.path ?? "").split(separator: "/") {
                let v = String(seg)
                if seen.contains(shortToken(v)) { continue }
                if let jwt = decodeJWT(v) {
                    var detail = "JWT di path URL · alg " + jwt.alg
                    if !jwt.exp.isEmpty { detail += " · exp " + jwt.exp }
                    detail += " — URL tersimpan di log server/proxy"
                    out.append(TokenFinding(kind: "JWT", location: "Path (URL)", name: "path", value: shortToken(v), detail: detail))
                    seen.insert(shortToken(v))
                }
            }
        }
        for body in [event.reqBody, event.resBody] where !body.isEmpty {
            guard let data = body.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            func walk(_ obj: [String: Any], depth: Int) {
                guard depth < 3 else { return }
                for (k, v) in obj {
                    let lk = k.lowercased()
                    if lk.contains("token") || lk.contains("sign") || lk == "sig" || lk.contains("signature") {
                        if let s = v as? String { classify(s, location: "Body JSON", name: k) }
                    } else if let nested = v as? [String: Any] { walk(nested, depth: depth + 1) }
                }
            }
            walk(json, depth: 0)
        }
        return out
    }

    static func parseM3U8(body: String, url: URL) -> M3U8Info? {
        guard body.hasPrefix("#EXTM3U") else { return nil }
        var variants = 0
        var segments = 0
        var drm = ""
        var drmKeyURI = ""
        var drmKeyIV = ""
        for line in body.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("#EXT-X-KEY") {
                let attrs = parseKeyAttrs(String(t.dropFirst("#EXT-X-KEY:".count)))
                let method = attrs["METHOD"] ?? ""
                let uri = attrs["URI"] ?? ""
                let format = attrs["KEYFORMAT"] ?? ""
                drmKeyURI = uri
                drmKeyIV = attrs["IV"] ?? ""
                if method == "SAMPLE-AES" || method == "SAMPLE-AES-CTR" {
                    if format.lowercased().contains("streamingkeydelivery") || uri.hasPrefix("skd://") { drm = "FairPlay (SAMPLE-AES)" }
                    else if format.lowercased().contains("edef8ba9") { drm = "Widevine (" + method + ")" }
                    else if format.lowercased().contains("9a04f079") { drm = "PlayReady (" + method + ")" }
                    else { drm = "DRM (" + method + ")" }
                } else if method == "AES-128" {
                    drm = "AES-128 (enkripsi segmen, bukan DRM)"
                }
            }
            if t.hasPrefix("#EXT-X-STREAM-INF") { variants += 1 }
            else if !t.isEmpty && !t.hasPrefix("#") { segments += 1 }
        }
        let tokenParams = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .compactMap { item -> String? in
                guard let v = item.value, !v.isEmpty else { return nil }
                return item.name + "=" + shortToken(v, limit: 40)
            }
        return M3U8Info(variants: variants, segments: segments, tokenParams: tokenParams, isMaster: variants > 0, drm: drm, drmKeyURI: drmKeyURI, drmKeyIV: drmKeyIV)
    }

    /// Ambil resolusi "1920x1080" dari videoState ("... 1920x1080 rs4").
    static func parseResolution(_ s: String) -> (Int, Int)? {
        for token in s.split(separator: " ") {
            let parts = token.split(separator: "x")
            if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 {
                return (w, h)
            }
        }
        return nil
    }

    /// Cari jejak watermark sesi di URL: parameter sesi/token/uid yang
    /// panjang, atau UUID di path. Mengembalikan deskripsi singkat.
    static func sessionWatermark(in url: String) -> String? {
        guard let comps = URLComponents(string: url) else { return nil }
        let names = ["session", "sessionid", "sid", "token", "uid", "user", "viewer", "device"]
        for item in comps.queryItems ?? [] {
            if names.contains(item.name.lowercased()), let v = item.value, v.count >= 12 {
                return item.name + "=" + String(v.prefix(8)) + "…"
            }
        }
        let uuidPattern = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
        if let range = url.range(of: uuidPattern, options: .regularExpression) {
            return "UUID di URL: " + String(url[range].prefix(18)) + "…"
        }
        return nil
    }    /// Satu entri pssh mentah per KID (item 17).
    struct DrmPsshEntry: Codable {
        var hex: String = ""
        var system: String = ""
        var firstSeen: Date = Date()
    }

    static func drmPsshURL() -> URL {
        NativeDownloadIntake.supportDir.appendingPathComponent("mjr-drm-pssh.json")
    }

    static func loadDrmPssh() -> [String: [String: DrmPsshEntry]] {
        guard let data = try? Data(contentsOf: drmPsshURL()),
              let db = try? JSONDecoder().decode([String: [String: DrmPsshEntry]].self, from: data) else { return [:] }
        return db
    }

    /// Simpan pssh mentah per KID (item 17). Dipanggil dari appendForensic.
    static func saveDrmPssh(host: String, kids: [String], hex: String, system: String) {
        guard !kids.isEmpty, !hex.isEmpty else { return }
        var db = loadDrmPssh()
        var perHost = db[host] ?? [:]
        for kid in kids where perHost[kid] == nil {
            perHost[kid] = DrmPsshEntry(hex: hex, system: system, firstSeen: Date())
        }
        db[host] = perHost
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(db) { try? data.write(to: drmPsshURL()) }
    }    /// Diagnosis "kenapa video nggak jalan" dari event DRM + request di
    /// satu host. Kembalikan (level: error/warning/ok, teks).
    static func diagnoseDRM(hostEvents: [ForensicEvent]) -> [(level: String, text: String)] {
        var out: [(String, String)] = []
        let drm = hostEvents.filter { $0.kind == .drm }
        if drm.isEmpty {
            return [("ok", "Tidak ada event DRM di rekaman ini — halaman tidak memakai DRM (atau rekaman dimulai setelah DRM diinisialisasi).")]
        }
        let licReqs = hostEvents.filter { $0.kind == .request && $0.drmLicense }
        for r in licReqs where r.status >= 400 {
            out.append(("error", "Request lisensi gagal: HTTP \(r.status) — \(r.method) \(r.url). Server menolak; cek token/otentikasi di header request."))
        }
        for e in drm where e.algo == "keysystem" && e.message.contains("DITOLAK") {
            out.append(("error", "Akses DRM DITOLAK: \(e.keyInfo) — perangkat/browser ini tidak mendukung sistem tersebut."))
        }
        for e in drm where e.algo == "keystatus" {
            let m = e.message.lowercased()
            if m.contains("expired") || m.contains("output-restricted") || m.contains("internal-error") || m.contains("output-downscaled") {
                out.append(("warning", "Status kunci bermasalah: \(e.message) — kunci tidak usable, video bisa mentok."))
            }
        }
        let hasLicenseEvent = drm.contains { $0.algo == "license" }
        if hasLicenseEvent && licReqs.isEmpty {
            out.append(("warning", "Lisensi diminta CDM tapi request server lisensinya tidak tertangkap — mungkin dikirim sebelum rekaman dimulai, atau bukan lewat fetch/XHR."))
        }
        let manifestDRM = drm.contains { $0.algo == "m3u8" || $0.algo == "mpd" }
        let hasKeys = drm.contains { $0.algo == "setMediaKeys" || !$0.drmKids.isEmpty }
        if manifestDRM && !hasKeys {
            out.append(("warning", "Manifest ter-DRM tapi tidak ada MediaKeys/KID tercatat — video belum sampai tahap minta kunci (belum diputar?)."))
        }
        if out.isEmpty {
            out.append(("ok", "Tidak ada masalah terdeteksi dari rekaman ini — lisensi OK, kunci usable."))
        }
        return out
    }

    /// base64url (kunci ClearKey) -> hex. Dipakai perintah ffmpeg/shaka.
    static func hexFromBase64URL(_ s: String) -> String {
        var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return "" }
        return data.map { String(format: "%02x", $0) }.joined()
    }    /// Pindai respons/body API streaming: sistem DRM yang disebut +
    /// URL server lisensi (atau skd:// FairPlay). Dipakai untuk menandai
    /// API pemutar yang mengeluarkan stream ter-DRM.
    static func parseApiDRM(resBody: String, reqBody: String) -> (systems: [String], licenseURL: String) {
        let hay = (resBody + "\n" + reqBody).lowercased()
        var systems: [String] = []
        if hay.contains("widevine") { systems.append("Widevine") }
        if hay.contains("playready") { systems.append("PlayReady") }
        if hay.contains("fairplay") { systems.append("FairPlay") }
        if hay.contains("clearkey") { systems.append("ClearKey") }
        let lower = resBody + "\n" + reqBody
        var licenseURL = ""
        // Cari URL yang berbau lisensi di dalam body (JSON "licenseUrl").
        var idx = lower.startIndex
        while let r = lower[idx...].range(of: "http", options: .caseInsensitive) {
            var end = r.lowerBound
            while end < lower.endIndex && !"\"' ,<>}]\n".contains(lower[end]) { end = lower.index(after: end) }
            let url = String(lower[r.lowerBound..<end])
            let u = url.lowercased()
            if u.contains("license") || u.contains("licence") || u.contains("widevine") || u.contains("playready") || u.contains("fairplay") || u.contains("drm") || u.contains("getkey") {
                licenseURL = url
                break
            }
            idx = end
        }
        if licenseURL.isEmpty, let r = lower.range(of: "skd://", options: .caseInsensitive) {
            var end = r.lowerBound
            while end < lower.endIndex && !"\"' ,<>}]\n".contains(lower[end]) { end = lower.index(after: end) }
            licenseURL = String(lower[r.lowerBound..<end])
        }
        return (systems, licenseURL)
    }
    /// Parse atribut `K="v",K2="v2"` dari baris #EXT-X-KEY (koma di dalam
    /// tanda kutip tidak memisahkan atribut).
    static func parseKeyAttrs(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        var key = "", value = "", inQuotes = false, readingKey = true
        func flush() {
            if !key.isEmpty { out[key] = value }
            key = ""; value = ""; readingKey = true
        }
        for ch in s {
            if ch == "\"" { inQuotes.toggle(); continue }
            if ch == "=" && !inQuotes && readingKey { readingKey = false; continue }
            if ch == "," && !inQuotes { flush(); continue }
            if readingKey { key.append(ch) } else { value.append(ch) }
        }
        flush()
        return out
    }

    /// Urai pssh box (initData DRM) jadi (sistem, KID). Dipakai untuk
    /// cenc:pssh di MPD DASH; hook JS melakukan hal yang sama untuk EME.
    static func parsePssh(_ data: Data) -> (system: String, kids: [String]) {
        guard data.count >= 32,
              data[4] == 0x70, data[5] == 0x73, data[6] == 0x73, data[7] == 0x68 else { return ("", []) }
        func uuidHex(_ bytes: [UInt8]) -> String {
            let h = bytes.map { String(format: "%02x", $0) }.joined()
            return String(h.prefix(8)) + "-" + String(h.dropFirst(8).prefix(4)) + "-" + String(h.dropFirst(12).prefix(4)) + "-" + String(h.dropFirst(16).prefix(4)) + "-" + String(h.dropFirst(20))
        }
        let system: String
        switch uuidHex(Array(data[12..<28])) {
        case "edef8ba9-79d6-4ace-a3c8-27dcd51d21ed": system = "Widevine"
        case "9a04f079-9840-4286-ab92-e65be0885f95": system = "PlayReady"
        case "1077efec-c0b2-4d02-ace3-3c1e52e2fb4b": system = "Common (cenc)"
        default: system = uuidHex(Array(data[12..<28]))
        }
        var kids: [String] = []
        if data[8] >= 1 && data.count >= 36 {
            let count = Int(data[28]) << 24 | Int(data[29]) << 16 | Int(data[30]) << 8 | Int(data[31])
            var off = 32
            for _ in 0..<count {
                guard off + 16 <= data.count else { break }
                kids.append(uuidHex(Array(data[off..<(off + 16)])))
                off += 16
            }
        }
        return (system, kids)
    }

    /// Pindai MPD DASH: sistem DRM (dari schemeIdUri) + pssh (cenc:pssh
    /// base64 -> KID). Kembalikan (sistem, KID, hex pssh pertama) —
    /// kosong kalau tidak terproteksi.
    static func parseMPD(_ body: String) -> (systems: [String], kids: [String], psshHex: String) {
        var systems: [String] = []
        var kids: [String] = []
        var psshHex = ""
        var searchFrom = body.startIndex
        while let r = body[searchFrom...].range(of: "schemeIdUri") {
            let rest = body[r.upperBound...]
            guard let q1 = rest.firstIndex(of: "\""), let q2 = rest[rest.index(after: q1)...].firstIndex(of: "\"") else { break }
            let value = String(rest[rest.index(after: q1)..<q2]).lowercased()
            let name: String?
            if value.contains("edef8ba9") { name = "Widevine" }
            else if value.contains("9a04f079") { name = "PlayReady" }
            else if value.contains("1077efec") { name = "Common (cenc)" }
            else if value.contains("f239e769") { name = "Adobe Primetime" }
            else if value.contains("fairplay") { name = "FairPlay" }
            else { name = nil }
            if let n = name, !systems.contains(n) { systems.append(n) }
            searchFrom = q2
        }
        searchFrom = body.startIndex
        while let r = body[searchFrom...].range(of: "cenc:pssh") {
            let rest = body[r.upperBound...]
            guard let gt = rest.firstIndex(of: ">"), let lt = rest[gt...].firstIndex(of: "<") else { break }
            let b64 = String(rest[rest.index(after: gt)..<lt]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = Data(base64Encoded: b64), !data.isEmpty {
                let parsed = parsePssh(data)
                if !parsed.system.isEmpty && !systems.contains(parsed.system) { systems.append(parsed.system) }
                for k in parsed.kids where !kids.contains(k) { kids.append(k) }
                if psshHex.isEmpty { psshHex = data.prefix(64).map { String(format: "%02x", $0) }.joined() }
            }
            searchFrom = lt
        }
        return (systems, kids, psshHex)
    }
    /// Replace variable parts of a signed message with placeholders so
    /// the recipe shows the template, not one frozen sample.
    static func templateMessage(_ message: String) -> (String, [String]) {
        var out = message
        var varies: [String] = []
        if let re = try? NSRegularExpression(pattern: "\\b1[0-9]{9}\\b") {
            let range = NSRange(out.startIndex..., in: out)
            if re.firstMatch(in: out, range: range) != nil { varies.append("timestamp unix (10 digit)") }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "<timestamp>")
        }
        if let re = try? NSRegularExpression(pattern: "\\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\\b") {
            let range = NSRange(out.startIndex..., in: out)
            if re.firstMatch(in: out, range: range) != nil { varies.append("UUID") }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "<uuid>")
        }
        if let re = try? NSRegularExpression(pattern: "\\b[0-9a-fA-F]{32,}\\b") {
            let range = NSRange(out.startIndex..., in: out)
            if re.firstMatch(in: out, range: range) != nil { varies.append("nilai hex panjang (acak)") }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "<acak-hex>")
        }
        return (out, varies)
    }

    /// Operation name of a GraphQL request body, if any.
    static func gqlOperationName(_ body: String) -> String {
        if let r = body.range(of: "\"operationName\"") {
            let rest = body[r.upperBound...]
            if let q1 = rest.firstIndex(of: "\""), let q2 = rest[rest.index(after: q1)...].firstIndex(of: "\"") {
                let name = String(rest[rest.index(after: q1)..<q2])
                if !name.isEmpty { return name }
            }
        }
        for kw in ["query ", "mutation "] {
            if let r = body.range(of: kw) {
                let rest = body[r.upperBound...]
                let name = rest.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
                let clean = name.trimmingCharacters(in: CharacterSet(charactersIn: "({"))
                if !clean.isEmpty { return clean }
            }
        }
        return ""
    }

    /// Assemble the step-by-step recipe for one token finding.
    static func buildRecipe(token: TokenFinding, hostEvents: [ForensicEvent]) -> TokenRecipe {
        let title = "Resep token: " + token.name + " (" + token.kind + ")"
        var steps: [String] = []
        steps.append("Token muncul di " + token.location + " sebagai " + token.name + " = " + token.value + ".")
        var canRegenerate = false
        var key = ""
        var algo = ""
        var messageTemplate = ""
        if token.kind == "HMAC", let link = token.linkedHMAC, let hmac = hostEvents.first(where: { $0.id.uuidString == link }) {
            let algoLabel = hmac.algo + (hmac.hash.isEmpty ? "" : "-" + hmac.hash)
            steps.append("Token ini dibuat oleh " + algoLabel + " — nilainya sama persis dengan hasil HMAC yang terekam.")
            let (template, varies) = templateMessage(hmac.message)
            steps.append("Pesan yang ditandatangani: " + template + (varies.isEmpty ? "" : " — bagian yang berubah tiap request: " + varies.joined(separator: ", ") + "."))
            let keys = hostEvents.filter { $0.kind == .key && $0.time <= hmac.time }
            if let k = keys.last, !k.keyInfo.isEmpty {
                let mat = k.keyInfo
                steps.append("Kunci: " + String(mat.prefix(60)) + (mat.count > 60 ? "…" : "") + " (tertangkap saat importKey — lihat event Kunci).")
                canRegenerate = true
                key = mat
                algo = hmac.hash.isEmpty ? "SHA-1" : hmac.hash
                messageTemplate = template
            } else {
                steps.append("Kunci: tidak tertangkap lewat importKey — kemungkinan hardcoded di bundle JS halaman (cek Pemindai Secret di JS).")
            }
            let caller = hmac.stack.split(separator: "\n").first.map(String.init) ?? ""
            if !caller.isEmpty { steps.append("Dibuat oleh: " + caller + ".") }
            if !hmac.hex.isEmpty { steps.append("Hasil HMAC (hex): " + String(hmac.hex.prefix(80)) + ".") }
            steps.append(canRegenerate ? "Bisa dibuat ulang: YA — jalankan resep yang sama dengan nilai baru untuk bagian yang berubah (tombol Generate token)." : "Bisa dibuat ulang: TIDAK dari app — kunci tidak tertangkap; token hanya bisa dipakai ulang sampai kedaluwarsa.")
        } else if token.kind == "JWT" {
            steps.append("JWT — header + payload bisa dibaca di detail (alg, exp, iss, sub).")
            let algs = ["HS256", "HS384", "HS512", "RS256", "RS384", "RS512", "ES256"]
            algo = algs.first(where: { token.detail.contains($0) }) ?? "HS256"
            let keys = hostEvents.filter { $0.kind == .key }
            if let k = keys.last, !k.keyInfo.isEmpty {
                key = k.keyInfo
                canRegenerate = true
                steps.append("Kunci penanda tangan tertangkap di event Kunci — JWT baru bisa dibuat ulang dengan script (tombol di bawah).")
            } else {
                steps.append("JWT ini ditandatangani di luar jangkauan recorder (server-side, atau kuncinya tidak tertangkap) — tidak bisa dibuat ulang dari app; minta yang baru lewat login atau replay request penerbit.")
            }
        } else {
            steps.append("Pembuat token ini tidak tertangkap di rekaman — kemungkinan dibuat server-side (saat login) atau sebelum rekam dimulai.")
            steps.append("Cara dapat yang baru: replay request login/penerbit token yang terekam, atau login ulang di halaman.")
        }
        return TokenRecipe(title: title, steps: steps, canRegenerate: canRegenerate, key: key, algo: algo, messageTemplate: messageTemplate)
    }

    /// The request that issued a server-side token: the newest request
    /// whose response carried the token's name (JSON key or Set-Cookie),
    /// or whose URL looks like a login/token endpoint.
    static func issuingRequest(for token: TokenFinding, hostEvents: [ForensicEvent]) -> ForensicEvent? {
        let name = token.name.lowercased()
        if token.location.hasPrefix("Cookie") {
            if let m = hostEvents.last(where: { e in
                e.kind == .request && e.resHeaders.contains { $0.key.lowercased() == "set-cookie" && $0.value.lowercased().contains(name) }
            }) { return m }
        } else {
            let key = "\"" + token.name + "\""
            if let m = hostEvents.last(where: { $0.kind == .request && $0.resBody.contains(key) }) { return m }
        }
        let hints = ["login", "token", "auth", "oauth", "session", "signin", "sign-in"]
        return hostEvents.last(where: { event in event.kind == .request && hints.contains { hint in event.url.lowercased().contains(hint) } })
    }
}

// MARK: - Session state + recording control

extension NativeForensics {
    static let forensicEventCap = 500


    // MARK: - Direktori

    static var supportDir: URL { NativeDownloadIntake.supportDir }

    static var downloadsDirectory: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
    }

    /// Pasang forensik ke konfigurasi tab baru: bridge JS->native +
    /// hook script. Dipanggil dari NativeTabManager.makePageConfiguration
    /// (slice 3) — satu baris: `NativeForensics.install(into: &configuration)`.
    // @MainActor: menyentuh NativeForensicsStore.shared (.bridge) yang
    // @MainActor-isolated — tanpa ini Swift 6 menolak compile. Pemanggil
    // (NativeTabManager.makePageConfiguration) sudah @MainActor.
    @MainActor
    static func install(into configuration: inout CefPage.Configuration) {
        configuration.bridges.append(NativeForensicsStore.shared.bridge)
        configuration.userScripts.append(NativeForensicsHook.forensicsUserScript())
    }
}

// MARK: - State bridge (jawaban `mjrForensics.state()` dari halaman)

/// State yang dibaca hook saat dokumen baru dimuat (bootstrap): apakah
/// rekaman nyala + aturan intercept yang berlaku.
struct NativeForensicsState: Codable {
    var recording: Bool
    var interceptOn: Bool
    var rules: [InterceptRule]
}

// MARK: - Store rekaman

/// Penyimpanan rekaman forensik native (pengganti
/// `BrowserSession.forensicEvents` + `appendForensic` di iOS).
/// Satu store untuk semua tab; event dipisah per host seperti di iOS.
/// Bridge `mjrForensics` hidup di sini: satu instance untuk semua tab.
@MainActor @Observable
final class NativeForensicsStore {
    static let shared = NativeForensicsStore()
    static let forensicEventCap = 500

    var events: [String: [ForensicEvent]] = [:]
    var recording = false
    /// v1.2.52: jeda rekaman (R2-9), penghitung event terbuang karena cap,
    /// rule rekam-otomatis per host (item 9), sesi bernama (item 10).
    var paused = false
    var droppedCount: [String: Int] = [:]
    var autoRecordRules: [AutoRecordRule] = []
    var sessions: [String: [ForensicSession]] = [:]
    var drmOnly = false
    var pendingBreakpoint: ForensicEvent?
    var interceptRules: [InterceptRule] = []
    var interceptEnabled = true
    var storageDiff: [String] = []
    var startTime: Date?
    private var storageBefore: (cookies: String, local: [String: String], session: [String: String])?

    /// Jembatan JS->native (CefSwift 0.3.0, `CefBridge`): halaman
    /// memanggil `mjrForensics.event(json)` dan `mjrForensics.state('ping')`.
    /// Handler tidak pernah throw — event yang gagal decode dibuang diam-diam
    /// supaya promise di halaman tidak rejection.
    let bridge: CefBridge

    init() {
        bridge = CefBridge(name: "mjrForensics")
        loadInterceptRules()
        loadAutoRecordRules()
        bridge.handle("event") { [weak self] (json: String, call: CefBridge.Call) -> Bool in
            guard let self else { return false }
            self.append(jsonString: json, page: call.page)
            return true
        }
        bridge.handle("state") { [weak self] (_: String, _: CefBridge.Call) -> NativeForensicsState in
            guard let self else { return NativeForensicsState(recording: false, interceptOn: false, rules: []) }
            return NativeForensicsState(recording: self.recording && !self.paused, interceptOn: self.interceptEnabled, rules: self.interceptRules)
        }
    }

    // nonisolated: hanya menghitung path ~/Downloads, tidak menyentuh
    // state store — dipakai dari static func nonisolated (export HTML/JSON).
    nonisolated static var downloadsDirectory: URL { NativeForensics.downloadsDirectory }

    /// `DevToolsRouter.stringDict` (iOS) — ubah dict JS jadi [String: String].
    static func stringDict(_ value: Any?) -> [String: String] {
        guard let d = value as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in d { out[k] = String(describing: v) }
        return out
    }

    /// Dump storage halaman (cookie + local/sessionStorage) untuk diff
    /// sebelum/sesudah rekaman. Pengganti `fetchStorageDump` iOS
    /// (DevToolsBridge.storageDump).
    func storageDump(page: CefPage) async -> (cookies: String, local: [String: String], session: [String: String]) {
        let script = "(function(){var o={cookie:'',local:{},session:{}};try{o.cookie=document.cookie||'';}catch(e){}try{for(var i=0;i<localStorage.length;i++){var k=localStorage.key(i);o.local[k]=localStorage.getItem(k)||'';}}catch(e){}try{for(var i=0;i<sessionStorage.length;i++){var k=sessionStorage.key(i);o.session[k]=sessionStorage.getItem(k)||'';}}catch(e){}return JSON.stringify(o);})()"
        guard let json = try? await page.evaluateJavaScript(script, as: String.self),
              let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (cookies: "", local: [:], session: [:])
        }
        return (cookies: obj["cookie"] as? String ?? "",
                local: obj["local"] as? [String: String] ?? [:],
                session: obj["session"] as? [String: String] ?? [:])
    }

    /// Ekspor storage halaman aktif ke Downloads (JSON).
    func exportStorage(page: CefPage, host: String) async -> URL? {
        let dump = await storageDump(page: page)
        return StorageExporter.export(cookies: dump.cookies, local: dump.local, session: dump.session, host: host)
    }

    func clear(host: String) { events[host] = [] }
    func clearAll() { events = [:] }

    func append(jsonString: String, page: CefPage) {
        guard let data = jsonString.data(using: .utf8),
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let type = body["type"] as? String ?? "request"
        // Intercept & breakpoint work even when recording is off (they are
        // standalone tools); their events still land in the timeline.
        guard recording || type == "intercept" || type == "breakpoint" else { return }
        if paused && type != "intercept" && type != "breakpoint" { return }
        var event = ForensicEvent(
            kind: type == "hmac" ? .hmac : type == "key" ? .key : type == "hash" ? .hash : type == "ws" ? .ws : type == "dom" ? .dom : type == "track" ? .track : type == "sse" ? .sse : type == "eval" ? .eval : type == "wasm" ? .wasm : type == "webrtc" ? .webrtc : type == "drm" ? .drm : type == "sw" ? .sw : type == "idb" ? .idb : type == "perf" ? .perf : type == "permission" ? .permission : type == "console" ? .console : type == "storage" ? .storage : type == "intercept" || type == "breakpoint" ? .intercept : .request,
            method: body["method"] as? String ?? "",
            url: body["url"] as? String ?? "",
            status: (body["status"] as? NSNumber)?.intValue ?? 0,
            durationMs: (body["duration"] as? NSNumber)?.intValue ?? 0,
            reqHeaders: Self.stringDict(body["reqHeaders"]),
            reqBody: body["reqBody"] as? String ?? "",
            resHeaders: Self.stringDict(body["resHeaders"]),
            resBody: body["resBody"] as? String ?? "",
            mimeType: body["mime"] as? String ?? "",
            stack: body["stack"] as? String ?? "",
            algo: body["algo"] as? String ?? "",
            hash: body["hash"] as? String ?? "",
            keyInfo: body["key"] as? String ?? "",
            message: body["message"] as? String ?? "",
            hex: body["hex"] as? String ?? "",
            b64: body["b64"] as? String ?? "",
            direction: body["direction"] as? String ?? "",
            bpId: body["bpId"] as? String ?? "",
            finalURL: body["finalURL"] as? String ?? "",
            redirected: body["redirected"] as? Bool ?? false,
            drmKids: (body["kids"] as? [String]) ?? [],
            drmSystem: body["system"] as? String ?? "",
            drmSession: body["session"] as? String ?? "",
            challengeProto: body["challengeProto"] as? String ?? "",
            frame: body["frame"] as? String ?? "",
            videoState: body["videoState"] as? String ?? "")
        var companions: [ForensicEvent] = []
        if event.kind == .perf, let data = event.message.data(using: .utf8),
           let snap = try? JSONDecoder().decode(PerfSnapshot.self, from: data) {
            event.perf = snap
        }
        if event.kind == .request {
            let host = URL(string: event.url)?.host ?? "web"
            let hmacs = (events[host] ?? []).filter { $0.kind == .hmac }
            event.tokens = NativeForensics.findTokens(in: event, hmacEvents: hmacs)
            if event.url.contains(".m3u8"), let url = URL(string: event.url) {
                event.m3u8 = NativeForensics.parseM3U8(body: event.resBody, url: url)
            }
            let lowerURL = event.url.lowercased()
            if lowerURL.contains("graphql") || event.reqBody.contains("operationName") || event.reqBody.contains("\"query\"") {
                event.isGraphQL = true
                event.gqlOperation = NativeForensics.gqlOperationName(event.reqBody)
            }
            let ext = URL(string: event.url)?.pathExtension.lowercased() ?? ""
            event.isMedia = ["mp4", "mov", "m4v", "webm", "mkv", "ts", "m4a", "mp3"].contains(ext)
                || event.mimeType.lowercased().hasPrefix("video/")
                || event.mimeType.lowercased().hasPrefix("audio/")
            // API streaming yang butuh DRM: respons/body menyebut sistem
            // DRM atau URL server lisensi -> event DRM pendamping.
            let apiDRM = NativeForensics.parseApiDRM(resBody: event.resBody, reqBody: event.reqBody)
            if !apiDRM.systems.isEmpty || !apiDRM.licenseURL.isEmpty {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, status: event.status, algo: "api", keyInfo: apiDRM.systems.first ?? "", message: "API streaming butuh DRM: " + (apiDRM.systems.isEmpty ? "sistem tidak disebut" : apiDRM.systems.joined(separator: " + ")) + (apiDRM.licenseURL.isEmpty ? "" : " · server lisensi " + apiDRM.licenseURL), drmSystem: apiDRM.systems.first ?? ""))
            }
        }
        let host = URL(string: event.url)?.host ?? "web"
        // DRM dari playlist: m3u8 terenkripsi -> event DRM sendiri supaya
        // muncul di filter DRM + Temuan penting.
        if let m = event.m3u8, !m.drm.isEmpty {
            let sys = m.drm.contains("FairPlay") ? "FairPlay" : m.drm.contains("Widevine") ? "Widevine" : m.drm.contains("PlayReady") ? "PlayReady" : ""
            companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, status: event.status, algo: "m3u8", keyInfo: sys, message: "Playlist m3u8 terenkripsi DRM: " + m.drm + (m.drmKeyURI.isEmpty ? "" : " · key " + m.drmKeyURI), drmSystem: sys))
        }
        // DRM audio saja / video saja: manifest audio terenkripsi tapi
        // video tidak (atau sebaliknya).
        if event.kind == .request, let m = event.m3u8, !m.drm.isEmpty {
            let lowerURL = event.url.lowercased()
            let isAudio = lowerURL.contains("audio") || lowerURL.contains("aac") || event.resBody.contains("TYPE=AUDIO")
            let isVideo = lowerURL.contains("video") || lowerURL.contains("avc") || lowerURL.contains("h264") || event.resBody.contains("TYPE=VIDEO")
            let bucketM3u8 = (events[host] ?? []).filter { $0.kind == .request && $0.m3u8 != nil }
            if isAudio {
                let hasPlainVideo = bucketM3u8.contains { e in
                    let u = e.url.lowercased()
                    return (e.m3u8?.drm ?? "").isEmpty && (u.contains("video") || u.contains("avc") || u.contains("h264"))
                }
                let alreadyMarked = (events[host] ?? []).contains { $0.kind == .drm && $0.algo == "audio-drm" }
                if hasPlainVideo && !alreadyMarked {
                    companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "audio-drm", keyInfo: m.drm, message: "Hanya AUDIO yang terenkripsi DRM — videonya tidak terenkripsi.", drmSystem: event.drmSystem))
                }
            } else if isVideo {
                let hasPlainAudio = bucketM3u8.contains { e in
                    let u = e.url.lowercased()
                    return (e.m3u8?.drm ?? "").isEmpty && (u.contains("audio") || u.contains("aac"))
                }
                let alreadyMarked = (events[host] ?? []).contains { $0.kind == .drm && $0.algo == "video-drm" }
                if hasPlainAudio && !alreadyMarked {
                    companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "video-drm", keyInfo: m.drm, message: "Hanya VIDEO yang terenkripsi DRM — audionya tidak terenkripsi.", drmSystem: event.drmSystem))
                }
            }
        }
        // Kunci dipakai ulang di video lain (KID sama, URL halaman beda).
        if event.kind == .drm && !event.drmKids.isEmpty && ["cenc", "keysystem", "license", "license-response", "keystatus", "setMediaKeys", "hdcp"].contains(event.algo) {
            let bucketEvents = events[host] ?? []
            for kid in event.drmKids {
                let urls = Set(bucketEvents.filter { $0.kind == .drm && $0.drmKids.contains(kid) }.map { $0.url } + [event.url])
                let alreadyMarked = bucketEvents.contains { $0.kind == .drm && $0.algo == "key-reuse" && $0.drmKids.contains(kid) }
                if urls.count >= 2 && !alreadyMarked {
                    companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "key-reuse", keyInfo: event.keyInfo, message: "KID " + kid + " dipakai ulang di " + String(urls.count) + " video berbeda di situs ini.", drmKids: [kid], drmSystem: event.drmSystem))
                }
            }
        }
        // DRM dari MPD DASH: ContentProtection + cenc:pssh.
        let lowerExt = URL(string: event.url)?.pathExtension.lowercased() ?? ""
        if event.kind == .request && (lowerExt == "mpd" || event.mimeType.lowercased().contains("dash")) {
            let mpd = NativeForensics.parseMPD(event.resBody)
            if !mpd.systems.isEmpty {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, status: event.status, algo: "mpd", keyInfo: mpd.systems.first ?? "", message: "MPD DASH terproteksi DRM: " + mpd.systems.joined(separator: " + ") + (mpd.kids.isEmpty ? "" : " · KID " + mpd.kids.joined(separator: ", ")), hex: mpd.psshHex, drmKids: mpd.kids, drmSystem: mpd.systems.first ?? ""))
            }
        }
        // Sertifikat FairPlay (.cer/.der): dipakai player untuk membuat SPC.
        if event.kind == .request && (lowerExt == "cer" || lowerExt == "der" || event.mimeType.lowercased().contains("x-x509-ca-cert")) {
            companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, status: event.status, algo: "cert", keyInfo: "FairPlay", message: "Sertifikat FairPlay diunduh: " + event.url + " — dipakai player untuk membuat SPC (Server Playback Context) yang dikirim ke server kunci.", drmSystem: "FairPlay"))
        }
        // Rotasi kunci: KID baru yang belum pernah tercatat di host ini.
        if event.kind == .drm && !event.drmKids.isEmpty {
            let prevKids = Set((events[host] ?? []).flatMap { $0.drmKids })
            let newKids = Set(event.drmKids).subtracting(prevKids)
            if !prevKids.isEmpty && !newKids.isEmpty {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "key-rotation", keyInfo: event.keyInfo, message: "Kunci berganti di tengah stream (rotasi): KID baru " + newKids.sorted().joined(separator: ", ") + " — sebelumnya: " + prevKids.sorted().joined(separator: ", "), drmKids: Array(newKids), drmSystem: event.drmSystem, drmSession: event.drmSession))
            }
        }
        // AES-128 HLS: ambil kunci segmennya (bisa dilihat — bukan CDM).
        if let m = event.m3u8, m.drm.hasPrefix("AES-128"), !m.drmKeyURI.isEmpty {
            let keyURL = URL(string: m.drmKeyURI, relativeTo: URL(string: event.url))?.absoluteString ?? m.drmKeyURI
            let alreadyFetched = (events[host] ?? []).contains { $0.kind == .drm && $0.algo == "aes128-key" && $0.url == keyURL }
            if !alreadyFetched {
                let esc = keyURL.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
                Task { @MainActor in
                    _ = try? await page.evaluateJavaScript("window.__mjrForensicsFetchAESKey && window.__mjrForensicsFetchAESKey('" + esc + "')")
                }
            }
        }
        // Tautkan request server lisensi DRM: request dalam 10 detik
        // setelah event lisensi, yang POST atau URL-nya berbau lisensi.
        if event.kind == .request {
            let prior = events[host] ?? []
            let hasRecentLicense = prior.contains { e in
                e.kind == .drm && e.algo == "license" && event.time.timeIntervalSince(e.time) >= 0 && event.time.timeIntervalSince(e.time) <= 10
            }
            if hasRecentLicense {
                let lower = event.url.lowercased()
                if event.method.uppercased() == "POST" || lower.contains("license") || lower.contains("licence") || lower.contains("widevine") || lower.contains("playready") || lower.contains("fairplay") || lower.contains("fps") || lower.contains("drm") || lower.contains("getkey") {
                    event.drmLicense = true
                }
            }
        }
        // Multi-DRM: satu video pakai dua sistem sekaligus.
        if event.kind == .drm {
            let systems = Set(((events[host] ?? []).filter { $0.kind == .drm }.map { $0.drmSystem } + [event.drmSystem]).filter { !$0.isEmpty })
            let alreadyMarked = (events[host] ?? []).contains { $0.kind == .drm && $0.algo == "multi-drm" }
            if systems.count >= 2 && !alreadyMarked {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "multi-drm", keyInfo: event.keyInfo, message: "Multi-DRM: video ini pakai " + systems.sorted().joined(separator: " + ") + " sekaligus.", drmSystem: event.drmSystem))
            }
        }
        // Klaim L1 palsu: Widevine/PlayReady HW_SECURE di iOS — iOS tidak
        // punya CDM hardware untuk sistem non-Apple.
        if event.kind == .drm && event.algo == "keysystem" && event.message.contains("HW_SECURE") && (event.keyInfo.contains("widevine") || event.keyInfo.contains("playready")) {
            let alreadyMarked = (events[host] ?? []).contains { $0.kind == .drm && $0.algo == "fake-l1" }
            if !alreadyMarked {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "fake-l1", keyInfo: event.keyInfo, message: "Klaim L1 (hardware) untuk " + event.keyInfo + " di iOS — iOS tidak punya Widevine/PlayReady hardware; klaim ini kemungkinan hanya label konfigurasi situs, bukan kemampuan perangkat.", drmSystem: event.keyInfo))
            }
        }
        // HDCP downgrade: resolusi turun setelah HDCP bermasalah.
        if event.kind == .drm, let curRes = NativeForensics.parseResolution(event.videoState) {
            let prevRes = (events[host] ?? []).filter { $0.kind == .drm }.compactMap { NativeForensics.parseResolution($0.videoState) }
            let maxPrev = prevRes.max(by: { $0.0 * $0.1 < $1.0 * $1.1 })
            let hdcpTrouble = (events[host] ?? []).contains { e in
                (e.kind == .drm && e.algo == "hdcp" && !e.message.contains("usable")) || (e.kind == .drm && e.algo == "keystatus" && (e.message.lowercased().contains("output-restricted") || e.message.lowercased().contains("output-downscaled")))
            }
            let alreadyMarked = (events[host] ?? []).contains { $0.kind == .drm && $0.algo == "hdcp-downgrade" }
            if let max = maxPrev, curRes.0 * curRes.1 < max.0 * max.1, hdcpTrouble, !alreadyMarked {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "hdcp-downgrade", keyInfo: event.keyInfo, message: "HDCP downgrade: resolusi turun dari \(max.0)x\(max.1) ke \(curRes.0)x\(curRes.1) setelah HDCP bermasalah — video sengaja diturunkan kualitasnya.", drmSystem: event.drmSystem))
            }
        }
        // PSSH dipakai ulang di situs lain (konten yang sama di-reupload).
        if event.kind == .drm && !event.drmKids.isEmpty && !event.hex.isEmpty {
            let db = NativeForensics.loadDrmPssh()
            var otherHosts: [String] = []
            for (h, perHost) in db where h != host {
                if perHost.values.contains(where: { $0.hex == event.hex }) { otherHosts.append(h) }
            }
            let alreadyMarked = (events[host] ?? []).contains { $0.kind == .drm && $0.algo == "pssh-reuse" && $0.hex == event.hex }
            if !otherHosts.isEmpty && !alreadyMarked {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "pssh-reuse", keyInfo: event.keyInfo, message: "PSSH ini juga dipakai di situs " + otherHosts.sorted().joined(separator: ", ") + " — kemungkinan konten yang sama di-reupload.", hex: event.hex, drmSystem: event.drmSystem))
            }
        }
        // Watermark sesi: ID sesi di URL manifest/lisensi.
        if event.kind == .request && (event.m3u8 != nil || event.drmLicense), let mark = NativeForensics.sessionWatermark(in: event.url) {
            let alreadyMarked = (events[host] ?? []).contains { $0.kind == .drm && $0.algo == "watermark" && $0.message.contains(mark) }
            if !alreadyMarked {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "watermark", keyInfo: "Watermark sesi", message: "Stream ini mengandung ID sesi di URL (" + mark + ") — server bisa melacak siapa yang menonton."))
            }
        }
        // Geo-blocking: server lisensi menolak dengan pesan wilayah.
        if event.kind == .request && event.drmLicense && event.status >= 400 {
            let lower = event.resBody.lowercased()
            let keywords = ["region", "country", "geo-block", "not available in your", "blocked in your country", "wilayah", "negara"]
            if let hit = keywords.first(where: { lower.contains($0) }) {
                let alreadyMarked = (events[host] ?? []).contains { $0.kind == .drm && $0.algo == "geo-block" }
                if !alreadyMarked {
                    let idx = lower.range(of: hit)?.lowerBound ?? lower.startIndex
                    let snippet = String(lower[idx...].prefix(120))
                    companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "geo-block", keyInfo: event.keyInfo, message: "Server lisensi menolak (HTTP \(event.status)) — kemungkinan geo-blocking: \"" + snippet + "\""))
                }
            }
        }
        var bucket = events[host] ?? []
        if bucket.count >= Self.forensicEventCap {
            let dropped = bucket.count - Self.forensicEventCap + 1
            bucket.removeFirst(dropped)
            droppedCount[host] = (droppedCount[host] ?? 0) + dropped
        }
        let keepEvent = !drmOnly || event.kind == .drm || event.m3u8 != nil || event.drmLicense || event.algo == "cert" || event.url.lowercased().contains("license")
        if keepEvent { bucket.append(event) }
        bucket.append(contentsOf: companions)
        events[host] = bucket
        if event.kind == .drm && !event.drmKids.isEmpty && !event.hex.isEmpty {
            NativeForensics.saveDrmPssh(host: host, kids: event.drmKids, hex: event.hex, system: event.drmSystem)
        }
        if type == "breakpoint" && !event.bpId.isEmpty {
            pendingBreakpoint = event
        }
    }

    func startRecording(host: String, page: CefPage?) {
        // Host rekaman = host tab yang sedang dibuka (dipakai panel).
        // Fresh recording for THIS website only — other sites' recordings
        // are kept.
        events[host] = []
        storageDiff = []
        startTime = Date()
        recording = true
        paused = false
        droppedCount[host] = 0
        ForensicCustodyLog.append(action: "start", host: host, session: "live", eventCount: 0)
        if let page {
            Task { @MainActor in
                storageBefore = await storageDump(page: page)
                _ = try? await page.evaluateJavaScript(NativeForensicsHook.recordFlagOn)
            }
            applyInterceptRules(to: page)
        }
    }

    func stopRecording(page: CefPage?) {
        recording = false
        paused = false
        let host = page?.url?.host() ?? "web"
        let recorded = events[host] ?? []
        if !recorded.isEmpty {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm"
            let name = "Sesi " + f.string(from: startTime ?? Date())
            sessions[host, default: []].append(ForensicSession(name: name, host: host, startedAt: startTime ?? Date(), events: recorded))
            ForensicCustodyLog.append(action: "stop", host: host, session: name, eventCount: recorded.count)
        }
        guard let page else { return }
        Task { @MainActor in
            _ = try? await page.evaluateJavaScript(NativeForensicsHook.recordFlagOff)
            let dump = await storageDump(page: page)
            var diff: [String] = []
            if let before = storageBefore {
                for (k, v) in dump.local where before.local[k] != v { diff.append("localStorage +/ubah: " + k + " = " + String(v.prefix(80))) }
                for k in before.local.keys where dump.local[k] == nil { diff.append("localStorage hapus: " + k) }
                for (k, v) in dump.session where before.session[k] != v { diff.append("sessionStorage +/ubah: " + k + " = " + String(v.prefix(80))) }
                for k in before.session.keys where dump.session[k] == nil { diff.append("sessionStorage hapus: " + k) }
                if before.cookies != dump.cookies { diff.append("cookies berubah") }
            }
            storageDiff = diff
        }
    }

    /// Jeda rekaman (R2-9): hook dimatikan, event yang sudah ada dipertahankan.
    func pauseRecording(page: CefPage?) {
        guard recording, !paused else { return }
        paused = true
        guard let page else { return }
        Task { @MainActor in
            _ = try? await page.evaluateJavaScript(NativeForensicsHook.recordFlagOff)
        }
        let host = page.url?.host() ?? "web"
        ForensicCustodyLog.append(action: "pause", host: host, session: "live", eventCount: events[host]?.count ?? 0)
    }

    func resumeRecording(page: CefPage?) {
        guard recording, paused else { return }
        paused = false
        guard let page else { return }
        Task { @MainActor in
            _ = try? await page.evaluateJavaScript(NativeForensicsHook.recordFlagOn)
        }
        applyInterceptRules(to: page)
        let host = page.url?.host() ?? "web"
        ForensicCustodyLog.append(action: "resume", host: host, session: "live", eventCount: events[host]?.count ?? 0)
    }

    /// Terapkan lagi flag rekam + aturan intercept ke satu tab (mis.
    /// setelah navigasi — walau bootstrap hook biasanya sudah
    /// mengambil state lewat bridge saat dokumen baru dimuat).
    func applyRecordingFlag(to page: CefPage) {
        // Rekam-otomatis (item 9): navigasi ke host yang cocok rule
        // memulai rekaman sendiri dengan pengaturan yang sedang aktif.
        if !recording, let host = page.url?.host(),
           autoRecordRules.contains(where: { $0.enabled && host.contains($0.host) }) {
            startRecording(host: host, page: page)
            return
        }
        guard recording, !paused else { return }
        Task { @MainActor in
            _ = try? await page.evaluateJavaScript(NativeForensicsHook.recordFlagOn)
        }
        applyInterceptRules(to: page)
    }

    // MARK: - v1.0.98: intercept & breakpoint rules

    static var interceptRulesFileURL: URL {
        NativeDownloadIntake.supportDir.appendingPathComponent("mjr-intercept-rules.json")
    }

    func loadInterceptRules() {
        guard let data = try? Data(contentsOf: Self.interceptRulesFileURL),
              let rules = try? JSONDecoder().decode([InterceptRule].self, from: data) else { return }
        interceptRules = rules
    }

    func saveInterceptRules() {
        guard let data = try? JSONEncoder().encode(interceptRules) else { return }
        try? data.write(to: Self.interceptRulesFileURL, options: .atomic)
    }

    static var autoRecordRulesFileURL: URL {
        NativeDownloadIntake.supportDir.appendingPathComponent("mjr-autorecord-rules.json")
    }

    func loadAutoRecordRules() {
        guard let data = try? Data(contentsOf: Self.autoRecordRulesFileURL),
              let rules = try? JSONDecoder().decode([AutoRecordRule].self, from: data) else { return }
        autoRecordRules = rules
    }

    func saveAutoRecordRules() {
        guard let data = try? JSONEncoder().encode(autoRecordRules) else { return }
        try? data.write(to: Self.autoRecordRulesFileURL, options: .atomic)
    }

    func deleteSession(host: String, id: UUID) {
        guard var list = sessions[host],
              let idx = list.firstIndex(where: { $0.id == id }) else { return }
        let removed = list.remove(at: idx)
        sessions[host] = list
        ForensicCustodyLog.append(action: "delete", host: host, session: removed.name, eventCount: removed.events.count)
    }

    /// Tandai / beri catatan pada satu event (R2-8).
    func annotateEvent(id: UUID, host: String, flagged: Bool, note: String) {
        guard var bucket = events[host],
              let idx = bucket.firstIndex(where: { $0.id == id }) else { return }
        bucket[idx].flagged = flagged
        bucket[idx].note = note
        events[host] = bucket
    }

    func importHARSession(data: Data, name: String) {
        let imported = NativeForensics.eventsFromHAR(data)
        guard !imported.isEmpty else { return }
        let host = URL(string: imported.first?.url ?? "")?.host ?? "impor-har"
        sessions[host, default: []].append(ForensicSession(name: name, host: host, startedAt: Date(), events: imported, imported: true))
        if events[host] == nil { events[host] = [] }
        ForensicCustodyLog.append(action: "import", host: host, session: name, eventCount: imported.count)
    }

    /// Pushes the rules + master switch to the current page (and re-pushes
    /// after every navigation via reapplyForensicsFlag).
    /// Push aturan + master switch ke satu tab. Dipanggil saat rekaman
    /// mulai, saat aturan berubah, dan saat navigasi (lewat bootstrap).
    func applyInterceptRules(to page: CefPage?) {
        guard let page else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(interceptRules),
              let json = String(data: data, encoding: .utf8) else { return }
        let script = "window.__mjrInterceptRules = " + json + "; window.__mjrInterceptOn = " + (interceptEnabled ? "true" : "false") + ";"
        Task { @MainActor in
            _ = try? await page.evaluateJavaScript(script)
        }
    }

    /// Resolves a paused breakpoint: "continue" (optionally with edited
    /// URL / headers / body) or "cancel" (the request fails as aborted).
    func resolveBreakpoint(_ event: ForensicEvent, action: String, newURL: String?, newHeaders: [String: String]?, newBody: String?, changedHeaders: [String: String]? = nil, page: CefPage?) {
        pendingBreakpoint = nil
        var args: [Any] = [event.bpId, action]
        args.append(newURL ?? NSNull())
        args.append(newHeaders ?? NSNull())
        args.append(newBody ?? NSNull())
        args.append(changedHeaders ?? NSNull())
        guard let data = try? JSONSerialization.data(withJSONObject: args),
              let json = String(data: data, encoding: .utf8) else { return }
        guard let page else { return }
        Task { @MainActor in
            _ = try? await page.evaluateJavaScript("if (window.__mjrBreakpointResolve) window.__mjrBreakpointResolve.apply(null, " + json + ");")
        }
    }



    struct DrmScanResult: Codable {
        struct Video: Codable {
            var src: String = ""
            var hasMediaKeys: Bool = false
            var keySystem: String = ""
        }
        var videos: [Video] = []
        var support: [String: Bool] = [:]
    }

    struct FingerprintResult: Codable {
        var userAgent: String = ""
        var language: String = ""
        var languages: String = ""
        var platform: String = ""
        var screen: String = ""
        var timezone: String = ""
        var timezoneOffset: Int = 0
        var canvasHash: String = ""
        var canvasSample: String = ""
        var webglRenderer: String = ""
        var webglVendor: String = ""
        var fonts: String = ""
        var hardwareConcurrency: Int = 0
        var deviceMemory: Double = 0
    }

    struct EmeScanResult: Codable {
        struct Finding: Codable {
            var system: String = ""
            var source: String = ""
            var snippet: String = ""
        }
        var found: [Finding] = []
    }

    static func forensicBaselineURL(host: String) -> URL {
        NativeDownloadIntake.supportDir.appendingPathComponent("mjr-forensic-baseline-" + host.replacingOccurrences(of: ".", with: "-") + ".json")
    }

    func saveForensicBaseline(host: String) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(events[host] ?? []) else { return }
        try? data.write(to: Self.forensicBaselineURL(host: host), options: .atomic)
    }

    func loadForensicBaseline(host: String) -> [ForensicEvent]? {
        guard let data = try? Data(contentsOf: Self.forensicBaselineURL(host: host)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([ForensicEvent].self, from: data)
    }

    func hasForensicBaseline(host: String) -> Bool {
        FileManager.default.fileExists(atPath: Self.forensicBaselineURL(host: host).path)
    }


    func exportJSON(host: String, pageURL: String) -> URL? {
        struct Report: Codable {
            var page: String
            var startedAt: Date
            var exportedAt: Date
            var events: [ForensicEvent]
            var storageDiff: [String]
        }
        let report = Report(
            page: pageURL,
            startedAt: startTime ?? Date(),
            exportedAt: Date(),
            events: events[host] ?? [],
            storageDiff: storageDiff)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(report) else { return nil }
        let hostDash = host.replacingOccurrences(of: ".", with: "-")
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        let stamp = f.string(from: Date())
        let name = "Forensik-" + hostDash + "-" + stamp + ".json"
        let url = Self.downloadsDirectory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: Self.downloadsDirectory, withIntermediateDirectories: true)
            try data.write(to: url)
            ForensicCustodyLog.append(action: "export", host: host, session: "live", eventCount: report.events.count)
            return url
        } catch { return nil }
    }

    // MARK: - Pindai halaman (port scan* iOS — evaluateJS -> page.evaluateJavaScript)

    /// Kumpulkan URL script eksternal + isi script inline halaman.
    private func collectPageScripts(page: CefPage) async -> (urls: [URL], inline: [String]) {
        let collect = "(function(){ var urls=[]; document.querySelectorAll('script[src]').forEach(function(s){ urls.push(s.src); }); var inline=[]; document.querySelectorAll('script:not([src])').forEach(function(s){ inline.push(s.textContent || ''); }); return JSON.stringify({urls: urls, inline: inline}); })();"
        guard let json = try? await page.evaluateJavaScript(collect, as: String.self),
              let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ([], [])
        }
        let urls = (obj["urls"] as? [String] ?? []).compactMap { URL(string: $0) }
        return (urls, obj["inline"] as? [String] ?? [])
    }

    /// Cookie halaman (document.cookie — hanya cookie non-HttpOnly milik
    /// origin yang sama. iOS membaca SEMUA cookie dari WKWebsiteDataStore,
    /// jadi di native sebagian script terproteksi bisa tidak ikut terunduh
    /// kalau butuh cookie HttpOnly — dicatat sebagai batasan).
    private func pageCookieHeader(page: CefPage) async -> String {
        (try? await page.evaluateJavaScript("document.cookie", as: String.self)) ?? ""
    }

    /// Unduh satu file JS/teks. Cookie hanya dikirim kalau host-nya sama
    /// dengan host halaman (jangan bocorkan cookie ke host lain).
    private func downloadText(url: URL, cookie: String, pageHost: String?) async -> String? {
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        if !cookie.isEmpty, let host = url.host, host == pageHost {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    /// Pindai secret hardcode di semua script halaman (inline + eksternal).
    func scanSecrets(page: CefPage) async -> [SecretFinding] {
        let (urls, inline) = await collectPageScripts(page: page)
        var findings: [SecretFinding] = []
        for (i, code) in inline.enumerated() {
            findings += SecretScanner.scan(text: code, file: "inline #" + String(i + 1))
        }
        let cookie = await pageCookieHeader(page: page)
        let host = page.url?.host()
        for url in urls {
            guard let text = await downloadText(url: url, cookie: cookie, pageHost: host) else { continue }
            findings += SecretScanner.scan(text: text, file: url.lastPathComponent)
        }
        return findings
    }

    /// Pindai sink/source XSS (innerHTML, eval, location.hash, cookie, ...).
    func scanSinks(page: CefPage) async -> [SinkFinding] {
        let (urls, inline) = await collectPageScripts(page: page)
        var findings: [SinkFinding] = []
        for (i, code) in inline.enumerated() {
            findings += SinkScanner.scan(text: code, file: "inline #" + String(i + 1))
        }
        let cookie = await pageCookieHeader(page: page)
        let host = page.url?.host()
        for url in urls {
            guard let text = await downloadText(url: url, cookie: cookie, pageHost: host) else { continue }
            findings += SinkScanner.scan(text: text, file: url.lastPathComponent)
        }
        return findings
    }

    /// Jalankan `window.__mjrForensicsScanDRM()` di halaman: daftar
    /// <video>/<audio> + probe 4 sistem DRM.
    func scanDRM(page: CefPage) async -> DrmScanResult? {
        let script = "window.__mjrForensicsScanDRM ? window.__mjrForensicsScanDRM() : '{\"videos\":[],\"support\":{}}'"
        guard let json = try? await page.evaluateJavaScript(script, as: String.self),
              let data = json.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(DrmScanResult.self, from: data) else { return nil }
        return parsed
    }

    /// Jalankan `window.__mjrForensicsFingerprint()` di halaman: hash
    /// canvas, renderer WebGL, font yang terdeteksi, info perangkat.
    func scanFingerprint(page: CefPage) async -> FingerprintResult? {
        let script = "window.__mjrForensicsFingerprint ? window.__mjrForensicsFingerprint() : '{}'"
        guard let json = try? await page.evaluateJavaScript(script, as: String.self),
              let data = json.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(FingerprintResult.self, from: data) else { return nil }
        return parsed
    }

    /// Jalankan `window.__mjrForensicsScanEME()` di halaman: cari jejak
    /// EME (requestMediaKeySystemAccess, keySystem, skd://, ...) di skrip
    /// inline + HTML halaman.
    func scanEME(page: CefPage) async -> EmeScanResult? {
        let script = "window.__mjrForensicsScanEME ? window.__mjrForensicsScanEME() : '{\"found\":[]}'"
        guard let json = try? await page.evaluateJavaScript(script, as: String.self),
              let data = json.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(EmeScanResult.self, from: data) else { return nil }
        return parsed
    }

    /// Pindai konfigurasi EME di skrip service worker: ambil scriptURL tiap
    /// registrasi, unduh, cari jejak EME yang sama seperti pindai inline.
    func scanServiceWorkerEME(page: CefPage) async -> [EmeScanResult.Finding] {
        let collect = "(function(){ if (!navigator.serviceWorker || !navigator.serviceWorker.getRegistrations) return Promise.resolve('[]'); return navigator.serviceWorker.getRegistrations().then(function(rs){ return JSON.stringify(rs.map(function(r){ var s = r.active || r.installing || r.waiting; return s ? s.scriptURL : ''; }).filter(function(u){ return !!u; })); }); })();"
        guard let json = try? await page.evaluateJavaScript(collect, as: String.self),
              let data = json.data(using: .utf8),
              let urls = try? JSONDecoder().decode([String].self, from: data), !urls.isEmpty else { return [] }
        let cookie = await pageCookieHeader(page: page)
        let host = page.url?.host()
        let keys = ["requestMediaKeySystemAccess", "com.widevine.alpha", "com.apple.fps", "com.microsoft.playready", "org.w3.clearkey", "createMediaKeys", "generateRequest", "setMediaKeys", "skd://"]
        var findings: [EmeScanResult.Finding] = []
        for urlString in urls {
            guard let url = URL(string: urlString),
                  let text = await downloadText(url: url, cookie: cookie, pageHost: host) else { continue }
            for key in keys {
                if let range = text.range(of: key) {
                    let lo = text.index(range.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
                    let hi = text.index(range.upperBound, offsetBy: 120, limitedBy: text.endIndex) ?? text.endIndex
                    let snippet = String(text[lo..<hi]).components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
                    findings.append(EmeScanResult.Finding(system: key, source: "service worker: " + url.lastPathComponent, snippet: snippet))
                    if findings.count >= 10 { break }
                }
            }
            if findings.count >= 10 { break }
        }
        return findings
    }
}

// MARK: - v1.2.52: sesi rekaman, rule rekam-otomatis, custody log, HAR, JWT penuh

/// Rule rekam-otomatis per host (item 9): host mengandung substring ini
/// -> rekaman mulai sendiri saat navigasi. Pola simpan sama seperti
/// InterceptRule (file JSON di Application Support).
struct AutoRecordRule: Identifiable, Codable {
    var id = UUID()
    var host: String
    var enabled = true
}

/// Satu sesi rekaman bernama per host (item 10 + R2-10). Hanya di memori
/// — hilang kalau app di-force-kill (item 2 tidak disetujui).
struct ForensicSession: Identifiable, Codable {
    var id = UUID()
    var name: String
    var host: String
    var startedAt = Date()
    var events: [ForensicEvent]
    var imported = false
}

/// Chain-of-custody log (R2-11): JSONL append-only di Application
/// Support (bukan Documents/Downloads, tidak dibagikan lewat LAN).
/// Tamper-evident, bukan tamper-proof: file-nya tetap bisa dihapus
/// dari luar app.
enum ForensicCustodyLog {
    static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("MJRBrowser", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("mjr-custody-log.jsonl")
    }

    static var deviceModel: String {
        var uts = utsname()
        uname(&uts)
        return withUnsafePointer(to: &uts.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
        }
    }

    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    static func append(action: String, host: String, session: String, eventCount: Int) {
        let entry: [String: Any] = [
            "time": ISO8601DateFormatter().string(from: Date()),
            "action": action,
            "host": host,
            "session": session,
            "device": deviceModel,
            "appVersion": appVersion,
            "eventCount": eventCount,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: entry),
              let bytes = (String(data: data, encoding: .utf8).map { $0 + "\n" })?.data(using: .utf8) else { return }
        let url = fileURL
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                try? handle.write(contentsOf: bytes)
                try? handle.close()
            }
        } else {
            try? bytes.write(to: url, options: .atomic)
        }
    }

    static func entries() -> [String] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init).suffix(200)
    }
}

extension NativeForensics {
    /// Parse file HAR menjadi event request (R2-10). Body/header dibatasi
    /// seperti tangkapan live. Token tidak dihitung ulang (butuh konteks
    /// HMAC) — analisis token tetap dari rekaman live.
    static func eventsFromHAR(_ data: Data) -> [ForensicEvent] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let log = obj["log"] as? [String: Any],
              let entries = log["entries"] as? [[String: Any]] else { return [] }
        func headers(_ d: [String: Any]) -> [String: String] {
            var h: [String: String] = [:]
            for item in (d["headers"] as? [[String: Any]] ?? []) {
                if let n = item["name"] as? String, let v = item["value"] as? String { h[n] = v }
            }
            return h
        }
        var out: [ForensicEvent] = []
        for entry in entries {
            guard let req = entry["request"] as? [String: Any], let url = req["url"] as? String else { continue }
            let resp = entry["response"] as? [String: Any] ?? [:]
            let reqBody = (req["postData"] as? [String: Any])?["text"] as? String ?? ""
            let resContent = (resp["content"] as? [String: Any]) ?? [:]
            let resBody = resContent["text"] as? String ?? ""
            let mime = resContent["mimeType"] as? String ?? ""
            var ev = ForensicEvent(
                kind: .request,
                method: req["method"] as? String ?? "GET",
                url: url,
                status: (resp["status"] as? NSNumber)?.intValue ?? 0,
                durationMs: Int((entry["time"] as? NSNumber)?.doubleValue ?? 0),
                reqHeaders: headers(req),
                reqBody: String(reqBody.prefix(4000)),
                resHeaders: headers(resp),
                resBody: String(resBody.prefix(20000)),
                mimeType: mime)
            let lower = url.lowercased()
            if lower.contains("graphql") || ev.reqBody.contains("operationName") || ev.reqBody.contains("\"query\"") {
                ev.isGraphQL = true
                ev.gqlOperation = gqlOperationName(ev.reqBody)
            }
            let ext = URL(string: url)?.pathExtension.lowercased() ?? ""
            ev.isMedia = ["mp4", "mov", "m4v", "webm", "mkv", "ts", "m4a", "mp3"].contains(ext)
                || mime.lowercased().hasPrefix("video/") || mime.lowercased().hasPrefix("audio/")
            out.append(ev)
        }
        return out
    }

    /// Payload JWT lengkap sebagai JSON (R2-6). Nilai klaim yang
    /// polanya seperti secret disamarkan — tidak pernah tampil utuh.
    static func decodeJWTPayload(_ token: String) -> String? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let payloadData = base64URLDecode(String(parts[1])),
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else { return nil }
        let secretKeys = ["token", "secret", "password", "passwd", "pwd", "api_key", "apikey", "auth", "credential", "session", "cookie", "private"]
        func masked(_ v: Any) -> Any {
            if let d = v as? [String: Any] {
                var o: [String: Any] = [:]
                for (k, val) in d {
                    if secretKeys.contains(where: { k.lowercased().contains($0) }) { o[k] = "••• (disamarkan)" }
                    else { o[k] = masked(val) }
                }
                return o
            }
            if let a = v as? [Any] { return a.map { masked($0) } }
            return v
        }
        guard let data = try? JSONSerialization.data(withJSONObject: masked(payload), options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    /// Token JWT utuh pertama yang ditemukan di header/body event
    /// (TokenFinding hanya menyimpan 120 karakter pertama, tidak cukup
    /// untuk decode payload).
    static func firstFullJWT(in event: ForensicEvent) -> String? {
        var candidates: [String] = []
        candidates.append(contentsOf: event.reqHeaders.values)
        candidates.append(contentsOf: event.resHeaders.values)
        candidates.append(event.reqBody)
        candidates.append(event.resBody)
        for c in candidates {
            if decodeJWT(c) != nil { return c }
            for piece in c.split(separator: " ") {
                let t = String(piece).trimmingCharacters(in: CharacterSet(charactersIn: "\"',;"))
                if t.filter({ $0 == "." }).count == 2, decodeJWT(t) != nil { return t }
            }
        }
        return nil
    }
}
