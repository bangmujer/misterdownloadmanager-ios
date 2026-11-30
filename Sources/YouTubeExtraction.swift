import Foundation
import YouTubeKit

/// YouTube stream extraction through b5i/YouTubeKit (no API key):
/// the package queries YouTube's internal API, scrapes the current
/// player JavaScript, and deciphers signatureCipher URLs plus the
/// throttling `n` parameter in Swift (JavaScriptCore). Its rows need
/// NO playback first, unlike the player-sniffer sources — but they
/// can still fail (e.g. a PO-token demand for the client), so the
/// sniffer and deep-scan rows stay as fallbacks and all sources
/// merge by URL. Failures are silent: no rows, no error UI.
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

    private static func fetchDeciphered(videoID: String) async -> VideoInfosWithDownloadFormatsResponse? {
        do {
            let model = YouTubeModel()
            let video = YTVideo(videoId: videoID)
            let pre = try await video.fetchStreamingInfosThrowing(youtubeModel: model, useCookies: nil)
            guard let player = pre.player else {
                MDMLog("[YT] fetch no-player videoID=\(videoID)")
                return nil
            }
            var result = try await video.fetchStreamingInfosWithDownloadFormatsThrowing(youtubeModel: model, useCookies: nil)
            try result.deciphersURLs(player: player)
            return result
        } catch {
            MDMLog("[YT] fetch error code=\((error as NSError).code) videoID=\(videoID)")
            return nil
        }
    }

    private static func rows(from result: VideoInfosWithDownloadFormatsResponse) -> [GrabbedMedia] {
        let rawTitle = result.videoInfos.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false) ? rawTitle : nil

        var bestAudio: (rank: Int, url: String)?
        var adaptive: [(height: Int, mp4: Bool, media: GrabbedMedia)] = []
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
                  let label = MediaDetector.YouTubeFormat.videoLabel(itag: itag, mime: mime) else { return }
            let media = GrabbedMedia(url: url.absoluteString, kind: .youtube,
                                     label: "YouTube \(label)", videoTitle: title)
            if isProgressive {
                progressive.append(media)
            } else {
                adaptive.append((height: format.height ?? 0, mp4: mime.contains("mp4"), media: media))
            }
        }
        for format in result.downloadFormats { consider(format, progressive: false) }
        for format in result.defaultFormats { consider(format, progressive: true) }

        // Best adaptive videos first (tallest, mp4 preferred at equal
        // height), top 6, each paired with the best audio so the
        // sheet downloads and muxes them like the other sources.
        let audioURL = bestAudio?.url
        let sorted = adaptive.sorted {
            if $0.height != $1.height { return $0.height > $1.height }
            return $0.mp4 && !$1.mp4
        }
        var rows: [GrabbedMedia] = []
        var seenLabels = Set<String>()
        for entry in sorted.prefix(6) {
            var media = entry.media
            media.audioURL = audioURL
            rows.append(media)
            seenLabels.insert(media.label)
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
