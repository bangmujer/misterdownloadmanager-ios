import Foundation
import YouTubeKit

/// YouTube stream extraction through b5i/YouTubeKit (no API key):
/// the package queries YouTube's internal API, scrapes the current
/// player JavaScript, and deciphers signatureCipher URLs plus the
/// throttling `n` parameter in Swift (JavaScriptCore). Its rows need
/// NO playback first, unlike the player-sniffer sources — but they
/// can still fail, so the sniffer and deep-scan rows stay as
/// fallbacks and all sources merge by URL. Failures are silent: no
/// rows, no error UI.
///
/// PO-token fix (v1.0.76): YouTubeKit's stock player request uses
/// the IOS client, and since Aug 2026 Google Video only serves the
/// first ~1 MB of those stream URLs — later ranged chunks come back
/// HTTP 403 because the URLs need a GVS proof-of-possession token,
/// which only the official YouTube app can mint (iOSGuard). Rather
/// than minting a token, the player request is now sent as the
/// VISIONOS client (the values yt-dlp ships: clientName VISIONOS
/// 1.02, RealityDevice17,1, client id 101), whose URLs Google Video
/// serves whole, with no token and no `n` parameter — verified from
/// the shell: ranges at byte 0 and at byte 2,000,000 both return
/// HTTP 206, where the IOS URLs return 206 then 403. VISIONOS
/// refuses "made for kids" videos (LOGIN_REQUIRED, zero formats),
/// so a format-less VISIONOS answer falls back to the stock IOS
/// request — same behaviour as before, 403 included. No token is
/// minted anywhere and no YouTubeKit code is changed: the VISIONOS
/// request is installed through YouTubeKit's own
/// `YouTubeModel.customHeaders` override for
/// `.videoInfosWithDownloadFormats`.
///
/// v1.0.77: on a real phone YouTube bot-gates the VISIONOS request
/// for some videos (the fetch itself throws, code 1, while the
/// stock IOS fetch on the same video succeeds), so the request now
/// also carries the watch page's `visitorData` as
/// `X-Goog-Visitor-Id` — the session the watch page just assigned.
/// The fetch error log now prints the error itself, not just its
/// code, so the next device round names the rejection.
enum YouTubeExtraction {

    static func videoID(from url: URL) -> String? {
        let host = (url.host ?? "").lowercased()
        if host == "youtu.be" {
            let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return id.isEmpty ? nil : id
        }
        guard host.hasSuffix("youtube.com") || host.hasSuffix("youtube-nocookie.com") else { return nil }
        // Path-based IDs: /shorts/<id>, /embed/<id>, /live/<id> carry
        // no ?v= query, so without this the extraction never runs
        // (and fails silently) on those pages.
        for prefix in ["/shorts/", "/embed/", "/live/"] {
            if url.path.hasPrefix(prefix) {
                let id = url.path.dropFirst(prefix.count).split(separator: "/").first.map(String.init) ?? ""
                return id.isEmpty ? nil : id
            }
        }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "v" })?.value
    }

    static func formats(for videoID: String) async -> [GrabbedMedia] {
        guard let result = await fetchDeciphered(videoID: videoID) else { return [] }
        return rows(from: result)
    }

    /// A fresh signed URL for ONE format (by itag) of a video: the
    /// recovery path when a queued download's signed URL is rejected
    /// (HTTP 403 — expired, IP-bound, or rate-limited). Same fetch +
    /// decipher flow as `formats(for:)`, but returns only the matching
    /// format's URL so the download can resume its remaining ranges
    /// against the new URL instead of dying. Nil when extraction
    /// fails or the itag is no longer offered.
    static func freshURL(videoID: String, itag: Int) async -> String? {
        guard let result = await fetchDeciphered(videoID: videoID) else { return nil }
        for format in result.downloadFormats where format.itag == itag {
            if let url = format.url { return url.absoluteString }
        }
        for format in result.defaultFormats where format.itag == itag {
            if let url = format.url { return url.absoluteString }
        }
        return nil
    }

    /// VISIONOS first (token-exempt URLs), stock IOS request as the
    /// fallback when VISIONOS returns no usable format.
    private static func fetchDeciphered(videoID: String) async -> VideoInfosWithDownloadFormatsResponse? {
        if let result = await fetchDeciphered(videoID: videoID, visionOS: true),
           hasUsableURL(result) {
            return result
        }
        return await fetchDeciphered(videoID: videoID, visionOS: false)
    }

    private static func hasUsableURL(_ result: VideoInfosWithDownloadFormatsResponse) -> Bool {
        result.downloadFormats.contains { $0.url != nil } ||
        result.defaultFormats.contains { $0.url != nil }
    }

    private static func fetchDeciphered(videoID: String, visionOS: Bool) async -> VideoInfosWithDownloadFormatsResponse? {
        do {
            let model = YouTubeModel()
            if visionOS {
                model.customHeaders[.videoInfosWithDownloadFormats] = visionOSPlayerHeaders(model: model)
            }
            let video = YTVideo(videoId: videoID)
            let pre = try await video.fetchStreamingInfosThrowing(youtubeModel: model, useCookies: nil)
            if visionOS, let visitorData = pre.visitorData, !visitorData.isEmpty {
                // The VISIONOS request is bot-gated without a visitor
                // ID on some videos/devices (device round v1.0.76: the
                // VISIONOS fetch threw while the stock IOS fetch on
                // the same video succeeded). Send the visitorData the
                // watch page just assigned to this session, the way a
                // real client does — YouTubeKit forwards
                // model.visitorData as the X-Goog-Visitor-Id header.
                model.visitorData = visitorData
            }
            guard let player = pre.player else {
                MJRLog("[YT] fetch no-player videoID=\(videoID) visionOS=\(visionOS)")
                return nil
            }
            var result = try await video.fetchStreamingInfosWithDownloadFormatsThrowing(youtubeModel: model, useCookies: nil)
            try result.deciphersURLs(player: player)
            MJRLog("[YT] fetch ok videoID=\(videoID) visionOS=\(visionOS) formats=\(result.downloadFormats.count + result.defaultFormats.count)")
            return result
        } catch {
            MJRLog("[YT] fetch error code=\((error as NSError).code) err=\(error) videoID=\(videoID) visionOS=\(visionOS)")
            return nil
        }
    }

    /// Player request as the VISIONOS InnerTube client (client id
    /// 101): same endpoint, method and shape as YouTubeKit's stock
    /// IOS request in `YouTubeModel.getFormatAdaptatives()`, only the
    /// client block, User-Agent and client headers change. Values
    /// match yt-dlp's `visionos` client (Dec 2026).
    private static func visionOSPlayerHeaders(model: YouTubeModel) -> HeadersList {
        HeadersList(
            url: URL(string: "https://www.youtube.com/youtubei/v1/player")!,
            method: .POST,
            headers: [
                .init(name: "Accept", content: "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"),
                .init(name: "Accept-Encoding", content: "gzip, deflate, br"),
                .init(name: "Host", content: "www.youtube.com"),
                .init(name: "User-Agent", content: "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"),
                .init(name: "Accept-Language", content: "\(model.selectedLocale);q=0.9"),
                .init(name: "Origin", content: "https://www.youtube.com/"),
                .init(name: "Referer", content: "https://www.youtube.com/"),
                .init(name: "Content-Type", content: "application/json"),
                .init(name: "X-Origin", content: "https://www.youtube.com"),
                .init(name: "X-Youtube-Client-Name", content: "101"),
                .init(name: "X-Youtube-Client-Version", content: "1.02"),
            ],
            customHeaders: [
                "X-Goog-Visitor-Id": .visitorData
            ],
            addQueryAfterParts: [
                .init(index: 0, encode: false, content: .query)
            ],
            httpBody: [
                #"""
                {
                  "contentCheckOk": true,
                  "context": {
                    "client": {
                      "clientName": "VISIONOS",
                      "clientVersion": "1.02",
                      "deviceMake": "Apple",
                      "deviceModel": "RealityDevice17,1",
                      "hl": "\#(model.selectedLocaleLanguageCode)",
                      "osName": "visionOS",
                      "osVersion": "26.5.23O471",
                      "timeZone": "UTC",
                      "userAgent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
                      "utcOffsetMinutes": 0
                    }
                  },
                  "playbackContext": {
                    "contentPlaybackContext": {
                      "html5Preference": "HTML5_PREF_WANTS"
                    }
                  },
                  "racyCheckOk": true,
                  "videoId": "
                """#,
                #""}"#
            ],
            parameters: [
                .init(name: "prettyPrint", content: "false")
            ]
        )
    }

    /// Codec name for the sheet label, from YouTubeKit's `codec`
    /// field — the bare codec ("avc1", "vp09", "av01", "mp4a",
    /// "opus"), parsed from the `codecs="…"` part of the mime type.
    /// NOTE: `mimeType` itself only carries the container
    /// ("video/mp4", "video/webm") — v1.0.79 read the codec from it
    /// and every row came out "Video · pisah". Falls back to the
    /// itag table (fixed YouTube format ids) when the field is
    /// missing.
    private static func codecName(codec: String?, itag: String) -> String {
        switch codec {
        case "avc1": return "H.264"
        case "vp09", "vp9": return "VP9"
        case "av01": return "AV1"
        case "vp08": return "VP8"
        case "mp4a": return "AAC"
        case "opus": return "Opus"
        default: break
        }
        switch itag {
        case "18", "22", "37", "38", "133", "134", "135", "136", "137", "160", "264", "266", "298", "299": return "H.264"
        case "43", "44", "45", "46": return "VP8"
        case "242", "243", "244", "247", "248", "271", "272", "278", "302", "303", "308", "313", "315": return "VP9"
        case "330", "331", "332", "333", "334", "335", "336", "337", "394", "395", "396", "397", "398", "399", "400", "401", "402", "403", "404", "405": return "AV1"
        case "139", "140", "141": return "AAC"
        case "249", "250", "251", "256", "258": return "Opus"
        case "171", "172": return "Vorbis"
        default: return "Video"
        }
    }

    private static func rows(from result: VideoInfosWithDownloadFormatsResponse) -> [GrabbedMedia] {
        let rawTitle = result.videoInfos.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false) ? rawTitle : nil

        var bestAudio: (rank: Int, url: String)?
        var adaptive: [(height: Int, muxable: Bool, resolution: String, media: GrabbedMedia)] = []
        var progressive: [GrabbedMedia] = []
        func consider(_ format: any AdaptiveDownloadFormat, progressive isProgressive: Bool) {
            guard let url = format.url else { return }
            let mime = format.mimeType ?? ""
            let itag = String(format.itag)
            if mime.hasPrefix("audio/") {
                if let rank = MediaDetector.YouTubeFormat.audioRanks[itag],
                   bestAudio == nil || rank < bestAudio!.rank {
                    bestAudio = (rank, url.absoluteString)
                }
                return
            }
            guard mime.hasPrefix("video/"),
                  let resolution = MediaDetector.YouTubeFormat.videoLabel(itag: itag, mime: mime) else { return }
            // The label names the codec and what happens to the audio.
            // Only H.264 rows are offered ("gabung"): iPhones cannot
            // decode VP9/AV1 in AVFoundation — proven on-device
            // 2026-12-03, an AV1 file downloads fine but AVFoundation
            // throws "Tidak Dapat Membuka" on load, the file will not
            // play, and no remux can run because the decode step
            // itself is impossible. A resolution whose only formats
            // are VP9/AV1 gets no row at all instead of a row that
            // downloads an unplayable file. The codec comes from
            // YouTubeKit's `codec` field, not from `mimeType`
            // (container only — see codecName).
            let codec = YouTubeExtraction.codecName(codec: format.codec, itag: itag)
            let muxable = codec == "H.264"
            guard muxable else { return }
            let media = GrabbedMedia(url: url.absoluteString, kind: .youtube,
                                     label: "YouTube \(resolution) · \(codec) · \(muxable ? "gabung" : "remux")", videoTitle: title)
            if isProgressive {
                progressive.append(media)
            } else {
                adaptive.append((height: format.height ?? 0, muxable: muxable, resolution: resolution, media: media))
            }
        }
        for format in result.downloadFormats { consider(format, progressive: false) }
        for format in result.defaultFormats { consider(format, progressive: true) }

        // Best adaptive videos first (tallest, muxable preferred at
        // equal height), each paired with the best audio so the sheet
        // downloads and muxes them like the other sources. Only
        // H.264 formats reach this list (see consider) — every row
        // here plays on iPhone and merges with its audio.
        // One row per resolution: YouTube offers the same resolution
        // in several codecs (H.264/VP9/AV1), and the sheet used to
        // show all of them as identical "YouTube 720p" rows. The
        // first entry per resolution wins; the rest are dropped.
        let audioURL = bestAudio?.url
        let sorted = adaptive.sorted {
            if $0.height != $1.height { return $0.height > $1.height }
            return $0.muxable && !$1.muxable
        }
        var rows: [GrabbedMedia] = []
        var seenResolutions = Set<String>()
        var seenLabels = Set<String>()
        for entry in sorted {
            guard !seenResolutions.contains(entry.resolution) else { continue }
            seenResolutions.insert(entry.resolution)
            var media = entry.media
            media.audioURL = audioURL
            rows.append(media)
            seenLabels.insert(media.label)
            if rows.count >= 6 { break }
        }
        // Progressive (video+audio in one file) rows only fill labels
        // the adaptive list did not cover, unpaired.
        for media in progressive where !seenLabels.contains(media.label) {
            rows.append(media)
            seenLabels.insert(media.label)
            if rows.count >= 8 { break }
        }
        // The audio track also gets its own row so it appears in the
        // Musik tab on its own (pisah) instead of only riding along
        // paired with the video rows.
        if let audioURL {
            rows.append(GrabbedMedia(url: audioURL, kind: .audio,
                                     label: "YouTube Audio", videoTitle: title))
        }
        return rows
    }
}
