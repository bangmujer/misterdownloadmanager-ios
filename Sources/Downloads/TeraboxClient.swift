import CryptoKit
import Foundation
import JavaScriptCore

/// Terabox share-link resolver, no login and no Terabox app: the same
/// anonymous flow Terabox's own web share page uses (read live from its
/// JS bundles, Dec 2026, and reproduced against a real share).
///
/// 1. `GET /wap/share/filelist?surl=…` — session cookies + `jsToken`
///    (hidden in an eval(decodeURIComponent("…%28%22TOKEN%22%29…")) blob).
/// 2. `GET /api/shorturlinfo?app_id=250528&shorturl=…&root=1` — `sign`,
///    `timestamp`, `shareid`, `uk`, and the root file list.
/// 3. Play (Putar): `GET /share/streaming?uk=…&shareid=…&type=M3U8_AUTO_<q>`
///    `&fid=<fs_id>&sign=<HMAC-SHA1(clienttype+channel+browserid+timestamp)>`
///    `&timestamp=…&jsToken=…&esl=1&isplayer=1&ehps=1&clienttype=0&app_id=250528`
///    `&web=1&channel=dubox` — HMAC key `iuuPc64E4Fhn0rTXEzrnbLph0o5qyEEa`
///    (hardcoded in Terabox's own public JS). Answers a real M3U8 playlist
///    (verified live: M3U8_AUTO_360 returns #EXTM3U; 1080 answers errno 130
///    when that transcode does not exist, so qualities are tried 1080→720→
///    480→360 until one returns a playlist). AVPlayer plays the playlist.
/// 4. Download (Unduh): `GET /api/home/info` returns `sign1/sign2/sign3/`
///    `timestamp`; the download sign is `base64(sign2_fn(sign3, sign1))`
///    where `sign2` is a JS function source evaluated in JavaScriptCore —
///    the shorturlinfo sign is NOT valid for the download (verified live:
///    GET and POST with it both answer errno 2). Then
///    `POST /share/download` — query `scene=&bdstoken=&shareid=&type=dlink`
///    `&sign=&timestamp=&need_speed=0` (+ the common params), form body
///    `product=share&uk=&fid_list="[<fs_id>]"&primaryid=` — answers a `dlink`
///    array, handed to the normal segmented download queue.
///    NOTE: /api/home/info answers HTTP 302 → / from this VM under every
///    variant tried (GET/POST, all param sets, browser headers, both
///    www.terabox.com and 1024terabox.com) — the sandbox egress looks
///    bot-gated for that sign-minting endpoint. Whether it answers on a
///    real phone is decided by the on-device test's [TB] logs, not by
///    this VM; the home/info step is logged so the result is visible.
/// 5. `GET /share/list?…&dir=…` — children of a shared folder (still
///    errno 2 in practice; flat shares resolve through shorturlinfo's
///    root list instead).
///
struct TeraboxFile: Identifiable, Hashable {
    var id: String { "\(fsID)-\(path)" }
    let fsID: Int64
    let name: String
    let path: String
    let size: Int64
    let isDir: Bool
    let thumbURL: String?

    enum Kind { case folder, video, image, audio, file }
    var kind: Kind {
        if isDir { return .folder }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4", "mov", "m4v", "mkv", "avi", "wmv", "webm", "flv", "3gp", "ts", "m2ts": return .video
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "svg", "bmp": return .image
        case "mp3", "m4a", "flac", "wav", "ogg", "aac": return .audio
        default: return .file
        }
    }
}

struct TeraboxError: LocalizedError {
    let errno: Int
    let message: String
    var errorDescription: String? { message }
}

final class TeraboxSession {
    /// Host substrings of Terabox and its mirrors (terabox.com,
    /// terabox.app, 1024terabox/1024tera, mirrobox, nephobox, dubox
    /// and the other *box mirrors). Anything else is not a Terabox
    /// share link — notably not dropbox.com, which also contains
    /// "box" but is a different service.
    private static let teraboxHosts = [
        "terabox", "mirrobox", "1024tera", "nephobox", "dubox",
        "4funbox", "terashare", "memorybox", "tibibox", "gibibox",
        "pebibox", "fancybox", "freemb", "tera1024",
    ]
    struct ParsedShare { let surl: String; let password: String?; let apiHost: String }

    private let userAgent: String
    private let session: URLSession
    private var cookies: [String: String] = [:]
    private var surl = ""
    private var apiBase = "https://www.terabox.com"
    private var baseReferer: String { apiBase + "/" }
    private var password: String?
    private var sign = ""
    private var timestamp = ""
    private var shareID = ""
    private var uk = ""
    private var jsToken: String?
    /// The web client's dp-logid: <6-digit session>"00"<8-digit user>"0001"
    /// (generated per session by its dplogid lib; a log id, not a secret).
    private var dpLogID: String = {
        let session = Int.random(in: 100000...999999)
        let user = Int.random(in: 10000000...99999999)
        return "\(session)00\(user)0001"
    }()
    /// The computed download sign + its timestamp, cached per session
    /// (the web client's getSign() does the same for a page lifetime).
    private var downloadSign: (sign: String, timestamp: String)?

    init(userAgent: String) {
        self.userAgent = userAgent
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        self.session = URLSession(configuration: config)
    }

    // MARK: - Share URL parsing

    /// Accepts the share forms Terabox hands out: `…/sharing/link?surl=…`,
    /// `…/s/<code>`, and mirror hosts (1024terabox / mirrobox). A
    /// password-protected link carries `pwd=…` in the query.
    static func parseShareURL(_ raw: String) -> ParsedShare? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let url = URL(string: text), let host = url.host?.lowercased() else { return nil }
        let isTeraboxHost = Self.teraboxHosts.contains { host.contains($0) }
        guard isTeraboxHost else { return nil }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func queryValue(_ name: String) -> String? {
            query.first { $0.name.lowercased() == name }?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let password = queryValue("pwd") ?? queryValue("password")
        // The share's own host answers the API: terabox.app shares
        // (like the one in the user's screenshot, www.terabox.app)
        // resolve against www.terabox.app, everything else against
        // www.terabox.com. Using the wrong host returns an error page.
        let apiHost = (host == "terabox.app" || host.hasSuffix(".terabox.app")) ? "www.terabox.app" : "www.terabox.com"
        if let surl = queryValue("surl"), !surl.isEmpty { return ParsedShare(surl: surl, password: password, apiHost: apiHost) }
        let parts = url.pathComponents.filter { $0 != "/" }
        if parts.count >= 2, parts[0].lowercased() == "s", !parts[1].isEmpty {
            return ParsedShare(surl: parts[1], password: password, apiHost: apiHost)
        }
        if parts.count == 1, !parts[0].isEmpty, parts[0].count >= 4 {
            return ParsedShare(surl: parts[0], password: password, apiHost: apiHost)
        }
        return nil
    }

    // MARK: - Resolve

    /// Resolves a share URL to its root file list. Retries once with a
    /// fresh jsToken when Terabox reports the token expired (4000023).
    func resolve(shareURL: String, password: String?) async throws -> [TeraboxFile] {
        guard let parsed = Self.parseShareURL(shareURL) else {
            throw TeraboxError(errno: -1, message: "Link Terabox tidak dikenali. Tempel link berbagi Terabox (…/sharing/link?surl=… atau …/s/…).")
        }
        surl = parsed.surl
        apiBase = "https://\(parsed.apiHost)"
        let typedPassword = password?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.password = (typedPassword?.isEmpty == false ? typedPassword : nil) ?? parsed.password
        try await fetchWAP()
        var lastError: TeraboxError?
        for attempt in 0..<2 {
            do {
                let json = try await shorturlinfo()
                let files = try parseShareResponse(json)
                MJRLog("[TB] resolve OK files=\(files.count)")
                return files
            } catch let error as TeraboxError where error.errno == 4000023 && attempt == 0 {
                lastError = error
                try await fetchWAP()
            }
        }
        throw lastError ?? TeraboxError(errno: -1, message: "Terabox tidak menjawab.")
    }

    /// Children of a shared folder (path as returned in `TeraboxFile.path`).
    func list(dir: String) async throws -> [TeraboxFile] {
        var items: [URLQueryItem] = baseQueryItems()
        items.append(URLQueryItem(name: "dir", value: dir))
        items.append(URLQueryItem(name: "page", value: "1"))
        items.append(URLQueryItem(name: "num", value: "100"))
        items.append(URLQueryItem(name: "order", value: "time"))
        items.append(URLQueryItem(name: "desc", value: "1"))
        let json = try await getJSON(path: "/share/list", query: items, referer: baseReferer)
        let errno = Self.intValue(json["errno"])
        guard errno == 0 else { throw Self.error(for: json) }
        return Self.files(from: json)
    }

    /// Signed direct download link for one file. The web client's exact
    /// flow: a computed sign from /api/home/info (NOT the shorturlinfo
    /// sign — that one answers errno 2 here), then POST /share/download
    /// with the sign/timestamp in the query and the file ids in the form
    /// body. The link expires quickly, so callers must start the
    /// download right away.
    func downloadLink(for file: TeraboxFile) async throws -> URL {
        let (sign, timestamp) = try await fetchDownloadSign()
        var query: [URLQueryItem] = commonQueryItems()
        query.append(contentsOf: [
            URLQueryItem(name: "scene", value: ""),
            URLQueryItem(name: "bdstoken", value: ""),
            URLQueryItem(name: "shareid", value: shareID),
            URLQueryItem(name: "type", value: "dlink"),
            URLQueryItem(name: "sign", value: sign),
            URLQueryItem(name: "timestamp", value: timestamp),
            URLQueryItem(name: "need_speed", value: "0"),
        ])
        let body: [String: String] = [
            "product": "share",
            "uk": uk,
            "fid_list": "[\(file.fsID)]",
            "primaryid": shareID,
        ]
        let json = try await postJSON(path: "/share/download", query: query, body: body, referer: baseReferer)
        let errno = Self.intValue(json["errno"])
        if errno != 0 { MJRLog("[TB] download errno=\(errno)") }
        guard errno == 0 else { throw Self.error(for: json) }
        // /share/download answers dlink as an ARRAY of objects
        // [{"dlink":"https://…","fs_id":…}], not a top-level string —
        // reading it as a string always failed with errno 0, so every
        // Unduh/Putar died after a successful resolve. Accept the
        // array shape first, then a plain string, then a string array.
        var dlinkString: String?
        if let arr = json["dlink"] as? [[String: Any]], let first = arr.first {
            dlinkString = Self.stringValue(first["dlink"])
        }
        if dlinkString == nil, let arr = json["dlink"] as? [String], let first = arr.first {
            dlinkString = first.isEmpty ? nil : first
        }
        if dlinkString == nil { dlinkString = Self.stringValue(json["dlink"]) }
        guard let dlink = dlinkString, let url = URL(string: dlink) else {
            MJRLog("[TB] download no-dlink errno=\(errno)")
            throw TeraboxError(errno: Int(errno), message: "Terabox tidak mengembalikan link unduhan (errno \(errno)).")
        }
        MJRLog("[TB] download dlinkHost=\(url.host ?? "-")")
        return url
    }

    /// Streaming (HLS) URL for one video file — the Putar path. The web
    /// client's own construction: sign = HMAC-SHA1(clienttype + channel +
    /// browserid + timestamp) with the key hardcoded in its public JS.
    /// Qualities are tried 1080 → 720 → 480 → 360; the first whose
    /// response is a playlist (#EXTM3U) wins (a missing transcode answers
    /// errno 130). AVPlayer plays the returned m3u8 URL natively.
    func streamURL(for file: TeraboxFile) async throws -> URL {
        guard let browserid = cookies["browserid"], !browserid.isEmpty else {
            throw TeraboxError(errno: -1, message: "Sesi Terabox tidak punya browserid — ulangi Cari file dulu.")
        }
        let timestamp = String(Int(Date().timeIntervalSince1970))
        let message = "0" + "dubox" + browserid + timestamp
        let key = SymmetricKey(data: Data(Self.streamingHMACKey.utf8))
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(message.utf8), using: key)
        let sign = mac.map { String(format: "%02x", $0) }.joined()
        for quality in [1080, 720, 480, 360] {
            var components = URLComponents(string: "\(apiBase)/share/streaming")!
            components.queryItems = [
                URLQueryItem(name: "uk", value: uk),
                URLQueryItem(name: "shareid", value: shareID),
                URLQueryItem(name: "type", value: "M3U8_AUTO_\(quality)"),
                URLQueryItem(name: "fid", value: String(file.fsID)),
                URLQueryItem(name: "sign", value: sign),
                URLQueryItem(name: "timestamp", value: timestamp),
                URLQueryItem(name: "jsToken", value: jsToken ?? ""),
                URLQueryItem(name: "esl", value: "1"),
                URLQueryItem(name: "isplayer", value: "1"),
                URLQueryItem(name: "ehps", value: "1"),
                URLQueryItem(name: "clienttype", value: "0"),
                URLQueryItem(name: "app_id", value: "250528"),
                URLQueryItem(name: "web", value: "1"),
                URLQueryItem(name: "channel", value: "dubox"),
            ]
            guard let url = components.url else { continue }
            do {
                let (data, _) = try await getData(url: url, referer: baseReferer)
                let text = String(data: data, encoding: .utf8) ?? ""
                if text.hasPrefix("#EXTM3U") {
                    MJRLog("[TB] stream quality=\(quality) ok")
                    return url
                }
                // A JSON errno (e.g. 130 = transcode missing) — try the
                // next quality down instead of failing the whole Putar.
                MJRLog("[TB] stream quality=\(quality) miss prefix=\(text.prefix(40))")
            } catch {
                MJRLog("[TB] stream quality=\(quality) error=\(error.localizedDescription)")
            }
        }
        throw TeraboxError(errno: -1, message: "Terabox tidak punya streaming untuk video ini (semua kualitas gagal).")
    }

    /// The download sign, computed the way the web client does: fetch the
    /// sign materials from /api/home/info, evaluate the sign2 JS function
    /// with (sign3, sign1) in JavaScriptCore, base64 the result. Cached
    /// per session, like the web client's getSign().
    private func fetchDownloadSign() async throws -> (sign: String, timestamp: String) {
        if let cached = downloadSign { return cached }
        let json = try await getJSON(path: "/api/home/info", query: commonQueryItems(), referer: baseReferer)
        let errno = Self.intValue(json["errno"])
        guard errno == 0 else {
            MJRLog("[TB] homeinfo errno=\(errno)")
            throw Self.error(for: json)
        }
        guard let sign1 = Self.stringValue(json["sign1"]),
              let sign2 = Self.stringValue(json["sign2"]),
              let sign3 = Self.stringValue(json["sign3"]),
              let timestamp = Self.stringValue(json["timestamp"]) ?? (json["timestamp"] as? NSNumber)?.stringValue,
              !sign1.isEmpty, !sign2.isEmpty, !sign3.isEmpty, !timestamp.isEmpty else {
            MJRLog("[TB] homeinfo missing sign fields keys=\(json.keys.sorted())")
            throw TeraboxError(errno: -1, message: "Terabox tidak mengembalikan bahan tanda tangan unduhan (home/info).")
        }
        guard let context = JSContext() else {
            throw TeraboxError(errno: -1, message: "Mesin JavaScript tidak tersedia untuk menghitung tanda tangan Terabox.")
        }
        context.setObject(sign2, forKeyedSubscript: "sign2src" as NSString)
        guard let fn = context.evaluateScript("new Function('return ' + sign2src)()"), !fn.isUndefined else {
            MJRLog("[TB] homeinfo sign2 eval failed")
            throw TeraboxError(errno: -1, message: "Gagal menjalankan fungsi tanda tangan Terabox.")
        }
        guard let result = fn.call(withArguments: [sign3, sign1])?.toString(), !result.isEmpty else {
            MJRLog("[TB] homeinfo sign2 call empty")
            throw TeraboxError(errno: -1, message: "Fungsi tanda tangan Terabox tidak mengembalikan nilai.")
        }
        // zd() in the web client is standard base64 of the string's bytes.
        let sign = Data(result.utf8).base64EncodedString()
        MJRLog("[TB] homeinfo ok sign=true ts=\(timestamp)")
        let cached = (sign: sign, timestamp: timestamp)
        downloadSign = cached
        return cached
    }

    /// The common query params the web client's axios instance adds to
    /// every API call (app_id/web/channel/clienttype/jsToken/dp-logid).
    private func commonQueryItems() -> [URLQueryItem] {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "app_id", value: "250528"),
            URLQueryItem(name: "web", value: "1"),
            URLQueryItem(name: "channel", value: "dubox"),
            URLQueryItem(name: "clienttype", value: "0"),
            URLQueryItem(name: "dp-logid", value: dpLogID),
        ]
        if let jsToken { items.append(URLQueryItem(name: "jsToken", value: jsToken)) }
        return items
    }

    /// The HMAC key for the streaming sign, hardcoded in Terabox's own
    /// public share-page JS (not a secret — it ships in their bundle).
    private static let streamingHMACKey = "iuuPc64E4Fhn0rTXEzrnbLph0o5qyEEa"

    // MARK: - API steps

    private func fetchWAP() async throws {
        var components = URLComponents(string: "\(apiBase)/wap/share/filelist")!
        components.queryItems = [URLQueryItem(name: "surl", value: surl)]
        guard let url = components.url else { return }
        let (data, _) = try await getData(url: url, referer: baseReferer)
        let body = String(data: data, encoding: .utf8) ?? ""
        jsToken = Self.extractJsToken(from: body)
        // The WAP page embeds the share's own sign/timestamp/shareid/uk
        // in its initial state JSON. /api/shorturlinfo REQUIRES them as
        // input — without them it answers errno 2 even for a live
        // share (verified 30 Nov 2026 on a real 7-file share: errno 2
        // without page params, errno 0 with them). baseQueryItems()
        // sends whatever is stored, so fill the fields here.
        let page = Self.extractPageParams(from: body)
        if let value = page.shareID, !value.isEmpty { shareID = value }
        if let value = page.uk, !value.isEmpty { uk = value }
        if let value = page.sign, !value.isEmpty { sign = value }
        if let value = page.timestamp, !value.isEmpty { timestamp = value }
        // Diagnostics only: which session pieces the WAP page actually
        // yielded (booleans, never values), so a phone test can be
        // read honestly. No behavior change.
        MJRLog("[TB] WAP jsToken=\(jsToken != nil) pageParams shareid=\(!shareID.isEmpty) uk=\(!uk.isEmpty) sign=\(!sign.isEmpty) ts=\(!timestamp.isEmpty)")
    }

    private func shorturlinfo() async throws -> [String: Any] {
        var items = baseQueryItems()
        items.append(URLQueryItem(name: "root", value: "1"))
        let json = try await getJSON(path: "/api/shorturlinfo", query: items, referer: baseReferer)
        let errno = Self.intValue(json["errno"])
        if errno != 0 { MJRLog("[TB] shorturlinfo errno=\(errno)") }
        guard errno == 0 else { throw Self.error(for: json) }
        return json
    }

    private func parseShareResponse(_ json: [String: Any]) throws -> [TeraboxFile] {
        // Prefer the response's fresh values, but keep the page
        // values when the response omits one (the page values are
        // what made shorturlinfo answer errno 0 in the first place).
        if let value = Self.stringValue(json["sign"]), !value.isEmpty { sign = value }
        if let value = Self.stringValue(json["timestamp"]), !value.isEmpty { timestamp = value }
        if let value = Self.stringValue(json["shareid"]), !value.isEmpty { shareID = value }
        if let value = Self.stringValue(json["uk"]), !value.isEmpty { uk = value }
        guard !sign.isEmpty, !shareID.isEmpty else {
            throw TeraboxError(errno: -1, message: "Terabox tidak mengembalikan tanda tangan berbagi (sign/shareid). Coba buka linknya di tab Browser dulu, lalu ulangi.")
        }
        return Self.files(from: json)
    }

    private func baseQueryItems() -> [URLQueryItem] {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "app_id", value: "250528"),
            URLQueryItem(name: "web", value: "1"),
            URLQueryItem(name: "channel", value: "dubox"),
            URLQueryItem(name: "clienttype", value: "0"),
        ]
        // The share code itself: /api/shorturlinfo (and /share/list)
        // cannot know which share is meant without it, and answer
        // errno 105 "share link error stat" — the failure seen on
        // real links before this was sent.
        if !surl.isEmpty { items.append(URLQueryItem(name: "shorturl", value: surl)) }
        if let jsToken { items.append(URLQueryItem(name: "jsToken", value: jsToken)) }
        if let password, !password.isEmpty { items.append(URLQueryItem(name: "pwd", value: password)) }
        if !sign.isEmpty { items.append(URLQueryItem(name: "sign", value: sign)) }
        if !timestamp.isEmpty { items.append(URLQueryItem(name: "timestamp", value: timestamp)) }
        if !shareID.isEmpty { items.append(URLQueryItem(name: "shareid", value: shareID)) }
        if !uk.isEmpty { items.append(URLQueryItem(name: "uk", value: uk)) }
        return items
    }

    // MARK: - HTTP + cookies

    private func getJSON(path: String, query: [URLQueryItem], referer: String?) async throws -> [String: Any] {
        var components = URLComponents(string: "\(apiBase)\(path)")!
        components.queryItems = query
        guard let url = components.url else {
            throw TeraboxError(errno: -1, message: "URL Terabox tidak valid.")
        }
        let (data, _) = try await getData(url: url, referer: referer)
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let json = object as? [String: Any] else {
            let preview = String(data: data.prefix(120), encoding: .utf8) ?? ""
            throw TeraboxError(errno: -1, message: "Respons Terabox bukan JSON: \(preview)")
        }
        return json
    }

    /// POST with a form-urlencoded body (the web client's apiPost), for
    /// /share/download: the query carries the signed params, the body
    /// carries product/uk/fid_list/primaryid.
    private func postJSON(path: String, query: [URLQueryItem], body: [String: String], referer: String?) async throws -> [String: Any] {
        var components = URLComponents(string: "\(apiBase)\(path)")!
        components.queryItems = query
        guard let url = components.url else {
            throw TeraboxError(errno: -1, message: "URL Terabox tidak valid.")
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        if !cookies.isEmpty {
            let header = cookies.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
            request.setValue(header, forHTTPHeaderField: "Cookie")
        }
        let encoded = body.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")" }.joined(separator: "&")
        request.httpBody = Data(encoded.utf8)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TeraboxError(errno: -1, message: "Tidak ada respons dari Terabox.")
        }
        captureCookies(from: http)
        guard (200..<300).contains(http.statusCode) else {
            throw TeraboxError(errno: http.statusCode, message: "Terabox menjawab HTTP \(http.statusCode). Coba lagi nanti.")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let json = object as? [String: Any] else {
            let preview = String(data: data.prefix(120), encoding: .utf8) ?? ""
            throw TeraboxError(errno: -1, message: "Respons Terabox bukan JSON: \(preview)")
        }
        return json
    }

    private func getData(url: URL, referer: String?) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        if !cookies.isEmpty {
            let header = cookies.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
            request.setValue(header, forHTTPHeaderField: "Cookie")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TeraboxError(errno: -1, message: "Tidak ada respons dari Terabox.")
        }
        captureCookies(from: http)
        guard (200..<300).contains(http.statusCode) else {
            throw TeraboxError(errno: http.statusCode, message: "Terabox menjawab HTTP \(http.statusCode). Coba lagi nanti.")
        }
        return (data, http)
    }

    private func captureCookies(from response: HTTPURLResponse) {
        for (rawKey, rawValue) in response.allHeaderFields {
            guard String(describing: rawKey).lowercased() == "set-cookie" else { continue }
            let value = String(describing: rawValue)
            for part in value.components(separatedBy: ",") {
                let first = part.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let kv = first.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2, !kv[0].isEmpty { cookies[kv[0]] = kv[1] }
            }
        }
    }

    // MARK: - Parsing helpers

    static func extractJsToken(from body: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "%28%22(.*?)%22%29", options: []),
              let match = regex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: body) else { return nil }
        let token = String(body[range])
        return token.isEmpty ? nil : token
    }

    /// The share's sign/timestamp/shareid/uk as embedded in the WAP
    /// page's initial-state JSON (`"shareid":…,"uk":…` and
    /// `"sign":"…","timestamp":…`). First matches win: on the live
    /// page the share state precedes the generic app-shell fields.
    static func extractPageParams(from body: String) -> (shareID: String?, uk: String?, sign: String?, timestamp: String?) {
        func first(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
                  let match = regex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
                  match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: body) else { return nil }
            let value = String(body[range])
            return value.isEmpty ? nil : value
        }
        let shareID = first(#""shareid":(\d+)"#)
        let uk = first(#""shareid":\d+,"uk":(\d+)"#) ?? first(#""uk":([1-9]\d*)"#)
        let sign = first(#""sign":"([0-9a-f]+)""#)
        let timestamp = first(#""timestamp":(\d+)"#)
        return (shareID, uk, sign, timestamp)
    }

    static func files(from json: [String: Any]) -> [TeraboxFile] {
        var raw: [[String: Any]]?
        if let list = json["list"] as? [[String: Any]] { raw = list }
        else if let data = json["data"] as? [String: Any], let list = data["list"] as? [[String: Any]] { raw = list }
        else if let data = json["data"] as? [[String: Any]] { raw = data }
        guard let list = raw else { return [] }
        return list.compactMap { entry in
            guard let name = stringValue(entry["server_filename"]) ?? stringValue(entry["filename"]),
                  !name.isEmpty else { return nil }
            let fsID = intValue(entry["fs_id"])
            let path = stringValue(entry["path"]) ?? "/\(name)"
            var thumb: String?
            if let thumbs = entry["thumbs"] as? [String: Any] {
                thumb = stringValue(thumbs["url3"]) ?? stringValue(thumbs["url2"]) ?? stringValue(thumbs["url1"])
            }
            thumb = thumb ?? stringValue(entry["thumb"])
            return TeraboxFile(
                fsID: fsID,
                name: name,
                path: path,
                size: intValue(entry["size"]),
                isDir: intValue(entry["isdir"]) == 1,
                thumbURL: thumb
            )
        }
    }

    static func error(for json: [String: Any]) -> TeraboxError {
        let errno = intValue(json["errno"])
        let showMsg = stringValue(json["show_msg"]) ?? stringValue(json["errmsg"]) ?? ""
        let message: String
        switch errno {
        case 105:
            message = "Link tidak ditemukan atau sudah tidak valid (errno 105)."
        case 9000:
            message = "Terabox belum tersedia di wilayah ini (errno 9000). Coba lewat VPN atau buka linknya di Browser."
        case 4000023:
            message = "Sesi Terabox kedaluwarsa (errno 4000023). Ulangi sekali lagi."
        case 400210:
            // Seen live on a real public video share when shorturlinfo
            // is called without a session: Terabox wants an extra
            // verification step. The client always fetches the WAP
            // page first for its cookies/jsToken; if this still
            // comes back, only the in-browser page (with its own
            // session) can pass it.
            message = "Terabox meminta verifikasi tambahan untuk link ini (errno 400210, need verify_v2). Buka linknya di tab Browser — kalau videonya bisa diputar di sana, salin linknya dari halaman itu dan ulangi di sini."
        case 2, -9:
            message = "Terabox menolak permintaan ini (errno \(errno)) — linknya mungkin butuh kode ekstraksi, sudah kedaluwarsa, atau tanda tangan unduhannya ditolak. Isi kode ekstraksinya kalau ada, atau ulangi Cari file."
        default:
            if showMsg.lowercased().contains("login") || showMsg.lowercased().contains("sign in") {
                message = "Link ini butuh login Terabox, jadi tidak bisa diunduh tanpa akun. Buka linknya di tab Browser dan login dulu."
            } else if showMsg.isEmpty {
                message = "Terabox menolak link ini (errno \(errno))."
            } else {
                message = "Terabox: \(showMsg) (errno \(errno))."
            }
        }
        return TeraboxError(errno: Int(errno), message: message)
    }

    static func intValue(_ value: Any?) -> Int64 {
        switch value {
        case let n as Int64: return n
        case let n as Int: return Int64(n)
        case let n as Double: return Int64(n)
        case let s as String: return Int64(s) ?? 0
        case let n as NSNumber: return n.int64Value
        default: return 0
        }
    }

    static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let s as String: return s.isEmpty ? nil : s
        case let n as Int64: return String(n)
        case let n as Int: return String(n)
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }
}
