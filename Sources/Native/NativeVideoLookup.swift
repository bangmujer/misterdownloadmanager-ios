import Foundation

// Video lookup untuk tombol video ekstensi upstream.
// Alur: ekstensi kirim {videoLookup: {page, src?, title?, referrer?,
// storeId?}, cookies, ...} -> app menjawab {lookup: {state, choices,
// token}}. Token dibuat app; ekstensi hanya menyimpan index pilihan.
// Saat dipilih (videoPick), app yang mengunduh URL pilihan itu sendiri
// (host-lah yang tahu pemetaan token+index -> URL).
//
// Cakupan v2 (jujur): file media langsung (mp4/webm/dll) + HLS .m3u8
// TANPA enkripsi (EXT-X-KEY) dan TANPA fMP4 (EXT-X-MAP) — segmen TS
// digabung jadi satu file .ts. DASH dan playlist terenkripsi menjawab
// {state: "failed", reason: "no-choices"} — ekstraksi halaman penuh
// (yang butuh data jaringan halaman) belum ada di app native.
//
// v3: YouTube — resolve lewat YouTubeExtraction (VISIONOS, client yang
// sama seperti app iOS; URL tanpa token, bisa diunduh utuh). Hanya baris
// H.264 yang ditawarkan (VP9/AV1 tidak bisa dibuka AVFoundation di iPhone
// — di Mac pun remux-nya tidak dijamin); tiap baris video dipasangkan
// dengan audio terbaik lalu di-merge jadi satu .mp4 oleh intake
// (NativeMediaMuxer). Baris progressive (satu file) dan audio saja juga
// ditawarkan.
enum NativeVideoLookup {
    struct Choice {
        var label: String
        var ext: String
        var size: Int64
        var height: Int
        var kbps: Int
        var audio: Bool
        var url: String // internal: URL yang diunduh saat dipilih
        var hls: Bool
        var fileName: String
        /// URL audio pasangan (YouTube adaptive): diunduh lalu di-merge
        /// dengan video jadi satu file. Nil untuk file tunggal.
        var audioURL: String?
    }

    struct Lookup {
        var state: String // "ready" | "failed"
        var choices: [Choice]
        var token: String
        var reason: String?
        var title: String
    }

    struct Variant {
        var url: String
        var bandwidth: Int
        var height: Int
    }

    private struct StoredLookup {
        var choices: [Choice]
        var title: String
        var referrer: String?
        var cookies: String?
    }

    private static let lock = NSLock()
    // Semua akses ke `stored` dijaga `lock` (NSLock) di atas; penanda ini
    // hanya memberi tahu compiler bahwa keamanan ditanggung penguncian manual.
    nonisolated(unsafe) private static var stored: [String: StoredLookup] = [:]

    // MARK: - Resolve

    static func resolve(page: String, src: String?, title: String?, referrer: String?, cookies: String?) async -> Lookup {
        let baseName = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = baseName.isEmpty ? "video" : baseName
        // YouTube dulu: player-nya memakai blob (src tidak bisa dipakai),
        // jadi resolve dari URL halaman (watch/shorts/embed/live/youtu.be).
        if let pageURL = URL(string: page),
           let videoID = YouTubeExtraction.videoID(from: pageURL) {
            return await resolveYouTube(videoID: videoID, pageTitle: title, referrer: referrer, cookies: cookies)
        }
        guard let src, !src.isEmpty, !src.hasPrefix("blob:"),
              let srcURL = URL(string: src),
              srcURL.scheme == "http" || srcURL.scheme == "https" else {
            return Lookup(state: "failed", choices: [], token: "", reason: "no-choices", title: name)
        }
        let lowerPath = srcURL.path.lowercased()
        if lowerPath.hasSuffix(".m3u8") {
            return await resolveHLS(srcURL: srcURL, baseName: name, referrer: referrer, cookies: cookies)
        }
        let mediaExts = ["mp4", "webm", "mov", "m4v", "mkv", "mp3", "m4a", "avi"]
        let ext = srcURL.pathExtension.lowercased()
        if mediaExts.contains(ext) {
            if let probe = try? await NativeSegmentedDownloader.probe(
                url: srcURL, referrer: referrer, cookies: cookies, post: nil, postType: nil) {
                let choice = Choice(
                    label: ext.uppercased(), ext: ext, size: probe.total ?? 0, height: 0, kbps: 0,
                    audio: ext == "mp3" || ext == "m4a", url: src, hls: false,
                    fileName: fileName(base: name, ext: ext), audioURL: nil)
                return store(choices: [choice], title: name, referrer: referrer, cookies: cookies)
            }
            return Lookup(state: "failed", choices: [], token: "", reason: "no-choices", title: name)
        }
        return Lookup(state: "failed", choices: [], token: "", reason: "no-choices", title: name)
    }

    // YouTube: baris YouTubeExtraction (H.264 + audio pasangan, lalu
    // progressive satu file, lalu audio saja). Tinggi diambil dari label
    // ("YouTube 1080p · H.264 · gabung") karena GrabbedMedia tidak
    // membawa tinggi.
    private static func resolveYouTube(videoID: String, pageTitle: String?, referrer: String?, cookies: String?) async -> Lookup {
        let rows = await YouTubeExtraction.formats(for: videoID)
        guard !rows.isEmpty else {
            let name = (pageTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return Lookup(state: "failed", choices: [], token: "", reason: "no-choices", title: name.isEmpty ? "video" : name)
        }
        let rawTitle = rows.first?.videoTitle ?? pageTitle ?? "video"
        let name = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = name.isEmpty ? "video" : name
        var choices: [Choice] = []
        for row in rows {
            if row.kind == .audio {
                choices.append(Choice(
                    label: row.label, ext: "m4a", size: 0, height: 0, kbps: 0,
                    audio: true, url: row.url, hls: false,
                    fileName: fileName(base: title, ext: "m4a"), audioURL: nil))
            } else if let audioURL = row.audioURL {
                // Gabungan video+audio — intake mengunduh keduanya lalu merge.
                choices.append(Choice(
                    label: row.label, ext: "mp4", size: 0, height: heightFromLabel(row.label), kbps: 0,
                    audio: false, url: row.url, hls: false,
                    fileName: fileName(base: title, ext: "mp4"), audioURL: audioURL))
            } else {
                // Progressive: video+audio sudah dalam satu file.
                choices.append(Choice(
                    label: row.label, ext: "mp4", size: 0, height: heightFromLabel(row.label), kbps: 0,
                    audio: false, url: row.url, hls: false,
                    fileName: fileName(base: title, ext: "mp4"), audioURL: nil))
            }
        }
        return store(choices: choices, title: title, referrer: referrer, cookies: cookies)
    }

    private static func heightFromLabel(_ label: String) -> Int {
        for part in label.split(separator: " ") {
            if part.hasSuffix("p"), let height = Int(part.dropLast()) { return height }
        }
        return 0
    }

    private static func resolveHLS(srcURL: URL, baseName: String, referrer: String?, cookies: String?) async -> Lookup {
        guard let text = try? await fetchText(url: srcURL, referrer: referrer, cookies: cookies) else {
            return Lookup(state: "failed", choices: [], token: "", reason: "no-choices", title: baseName)
        }
        if let variants = parseMasterPlaylist(text, base: srcURL), !variants.isEmpty {
            let choices = variants.map { variant in
                Choice(
                    label: variant.height > 0 ? "\(variant.height)p" : "HLS", ext: "ts",
                    size: 0, height: variant.height, kbps: variant.bandwidth / 1000,
                    audio: false, url: variant.url, hls: true,
                    fileName: fileName(base: baseName, ext: "ts"), audioURL: nil)
            }
            return store(choices: choices, title: baseName, referrer: referrer, cookies: cookies)
        }
        if let parts = try? parseMediaPlaylist(text, base: srcURL), !parts.isEmpty {
            let choice = Choice(
                label: "HLS", ext: "ts", size: 0, height: 0, kbps: 0,
                audio: false, url: srcURL.absoluteString, hls: true,
                fileName: fileName(base: baseName, ext: "ts"), audioURL: nil)
            return store(choices: [choice], title: baseName, referrer: referrer, cookies: cookies)
        }
        return Lookup(state: "failed", choices: [], token: "", reason: "no-choices", title: baseName)
    }

    // MARK: - Poll / pick

    static func lookup(token: String) -> Lookup? {
        lock.lock()
        defer { lock.unlock() }
        guard let stored = stored[token] else { return nil }
        return Lookup(state: "ready", choices: stored.choices, token: token, reason: nil, title: stored.title)
    }

    // Mulai unduhan pilihan + kembalikan lookup untuk balasan videoPick.
    // Nil kalau token tidak dikenal atau index di luar jangkauan.
    @discardableResult
    static func pick(token: String, choice: Int) -> Lookup? {
        lock.lock()
        guard let stored = stored[token], stored.choices.indices.contains(choice) else {
            lock.unlock()
            return nil
        }
        let chosen = stored.choices[choice]
        let referrer = stored.referrer
        let cookies = stored.cookies
        lock.unlock()
        let kind: String
        if chosen.audioURL != nil {
            kind = "youtube" // video+audio: intake unduh keduanya lalu merge
        } else if chosen.hls {
            kind = "hls"
        } else {
            kind = "file"
        }
        _ = NativeDownloadIntake.shared.addDownload(
            url: chosen.url, filename: chosen.fileName,
            referrer: referrer, cookies: cookies,
            post: nil, postType: nil, title: stored.title,
            kind: kind, audioURL: chosen.audioURL)
        return Lookup(state: "ready", choices: stored.choices, token: token, reason: nil, title: stored.title)
    }

    // Kamus balasan untuk ekstensi (hanya field tampilan — tanpa URL internal).
    static func dictionary(_ lookup: Lookup) -> [String: Any] {
        var dict: [String: Any] = ["state": lookup.state, "token": lookup.token]
        if lookup.state == "ready" {
            dict["choices"] = lookup.choices.map { choice -> [String: Any] in
                var item: [String: Any] = ["label": choice.label, "ext": choice.ext, "size": choice.size]
                if choice.height > 0 { item["height"] = choice.height }
                if choice.kbps > 0 { item["kbps"] = choice.kbps }
                if choice.audio { item["audio"] = true }
                return item
            }
        } else if let reason = lookup.reason {
            dict["reason"] = reason
        }
        return dict
    }

    // MARK: - Playlist HLS

    static func fetchText(url: URL, referrer: String?, cookies: String?) async throws -> String {
        var request = URLRequest(url: url)
        if let cookies, !cookies.isEmpty { request.setValue(cookies, forHTTPHeaderField: "Cookie") }
        if let referrer, !referrer.isEmpty { request.setValue(referrer, forHTTPHeaderField: "Referer") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "MJRVideo", code: (response as? HTTPURLResponse)?.statusCode ?? -1, userInfo: [NSLocalizedDescriptionKey: "Playlist HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)"])
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "MJRVideo", code: -2, userInfo: [NSLocalizedDescriptionKey: "Playlist bukan teks UTF-8"])
        }
        return text
    }

    // Master playlist -> varian (terbaik dulu). Nil kalau bukan master.
    static func parseMasterPlaylist(_ text: String, base: URL) -> [Variant]? {
        var variants: [Variant] = []
        let lines = text.components(separatedBy: .newlines)
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attrs = line.dropFirst("#EXT-X-STREAM-INF:".count)
                var bandwidth = 0
                var height = 0
                for part in attrs.split(separator: ",") {
                    let pair = part.split(separator: "=", maxSplits: 1)
                    guard pair.count == 2 else { continue }
                    let key = pair[0].trimmingCharacters(in: .whitespaces)
                    let value = pair[1].trimmingCharacters(in: .whitespaces)
                    if key == "BANDWIDTH" { bandwidth = Int(value) ?? 0 }
                    if key == "RESOLUTION" {
                        let dims = value.split(separator: "x")
                        if dims.count == 2 { height = Int(dims[1]) ?? 0 }
                    }
                }
                var next = index + 1
                while next < lines.count {
                    let candidate = lines[next].trimmingCharacters(in: .whitespaces)
                    if !candidate.isEmpty && !candidate.hasPrefix("#") {
                        if let resolved = URL(string: candidate, relativeTo: base)?.absoluteURL {
                            variants.append(Variant(url: resolved.absoluteString, bandwidth: bandwidth, height: height))
                        }
                        break
                    }
                    next += 1
                }
            }
            index += 1
        }
        return variants.isEmpty ? nil : variants.sorted { $0.bandwidth > $1.bandwidth }
    }

    // Media playlist -> URL segmen (berurutan). Tolak yang terenkripsi
    // (EXT-X-KEY) dan fMP4 (EXT-X-MAP) — keduanya belum didukung v2.
    static func parseMediaPlaylist(_ text: String, base: URL) throws -> [URL] {
        if text.contains("#EXT-X-KEY") {
            throw NSError(domain: "MJRVideo", code: -3, userInfo: [NSLocalizedDescriptionKey: "Playlist HLS terenkripsi (EXT-X-KEY) belum didukung"])
        }
        if text.contains("#EXT-X-MAP") {
            throw NSError(domain: "MJRVideo", code: -4, userInfo: [NSLocalizedDescriptionKey: "Segmen fMP4 (EXT-X-MAP) belum didukung"])
        }
        var urls: [URL] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if let resolved = URL(string: line, relativeTo: base)?.absoluteURL {
                urls.append(resolved)
            }
        }
        return urls
    }

    // MARK: - Bantuan

    private static func store(choices: [Choice], title: String, referrer: String?, cookies: String?) -> Lookup {
        let token = UUID().uuidString
        lock.lock()
        stored[token] = StoredLookup(choices: choices, title: title, referrer: referrer, cookies: cookies)
        lock.unlock()
        return Lookup(state: "ready", choices: choices, token: token, reason: nil, title: title)
    }

    private static func fileName(base: String, ext: String) -> String {
        var out = base
        for bad in ["/", "\\", ":"] {
            out = out.replacingOccurrences(of: bad, with: "_")
        }
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.isEmpty { out = "video" }
        if out.count > 150 { out = String(out.prefix(150)) }
        return "\(out).\(ext)"
    }
}
