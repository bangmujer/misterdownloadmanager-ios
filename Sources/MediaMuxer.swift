import AVFoundation
import Foundation

/// Native replacement for the console scripts' FFmpeg.wasm mux step:
/// DASH video + audio arrive as separate files (Facebook/Instagram
/// serve no muxed single file), and AVFoundation can combine them
/// without re-encoding when both are MP4-family (H.264 video +
/// AAC audio), which is what these CDNs serve. Passthrough export
/// keeps the original quality and runs in seconds. Anything else
/// (odd codecs, a failed export) throws, and the caller falls back
/// to queueing the two files separately.
enum MediaMuxer {

    /// Downloads one DASH Representation to a temp file with the
    /// browser's UA + page referer (the signed CDN URLs need no
    /// cookies, but the referer keeps picky CDNs happy). When a PO
    /// token is supplied it is attached as pot=, googlevideo hosts
    /// only — other CDNs are untouched. The download runs in 1 MB
    /// segments with resume, so a large track survives slow links
    /// that a single 180-second request cannot.
    static func downloadFile(url: URL, referer: String?, userAgent: String, poToken: String? = nil, videoID: String? = nil) async throws -> URL {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tmp")
        try await downloadTrack(url: url, videoID: videoID, referer: referer, userAgent: userAgent, poToken: poToken, destination: destination, onBytes: nil)
        return destination
    }

    private static let segmentSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config)
    }()

    /// Downloads one track in 1 MB segments with resume. One
    /// connection for googlevideo (the standing rule), 3 retries
    /// per segment, one signed-URL refresh + re-mint on 403/410.
    /// The `itag` is read from the URL itself, so it stays correct
    /// across a refresh.
    static func downloadTrack(
        url: URL,
        videoID: String?,
        referer: String?,
        userAgent: String,
        poToken: String?,
        destination: URL,
        onBytes: (@Sendable (Int64) -> Void)?
    ) async throws {
        let chunk: Int64 = 1_048_576
        let maxRetries = 3
        var currentURL = url
        var token = poToken
        var refreshed = false
        var offset: Int64 = 0
        var total: Int64 = -1
        var attempt = 0

        try? FileManager.default.removeItem(at: destination)
        _ = FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        func itag(of url: URL) -> Int? {
            URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "itag" })?.value.flatMap(Int.init)
        }

        while total < 0 || offset < total {
            try Task.checkCancellation()
            let end = total < 0 ? offset + chunk - 1 : min(offset + chunk - 1, total - 1)
            var request = URLRequest(url: currentURL.appendingPoToken(token))
            request.timeoutInterval = 60
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            if let referer, !referer.isEmpty { request.setValue(referer, forHTTPHeaderField: "Referer") }

            do {
                let (data, response) = try await Self.segmentSession.data(for: request)
                let http = response as? HTTPURLResponse
                let status = http?.statusCode ?? -1

                if status == 403 || status == 410 {
                    guard !refreshed, let videoID, let itag = itag(of: currentURL),
                          let fresh = await YouTubeExtraction.freshURL(videoID: videoID, itag: itag),
                          let freshURL = URL(string: fresh) else {
                        MDMLog("[DL] segment status=\(status) host=\(currentURL.host ?? "-") menyerah")
                        throw NSError(domain: "MDMMuxer", code: status, userInfo: [
                            NSLocalizedDescriptionKey: "Signed URL ditolak (\(status))."
                        ])
                    }
                    refreshed = true
                    currentURL = freshURL
                    token = try? await PoTokenService.shared.token(for: videoID)
                    MDMLog("[DL] segment status=\(status) refresh pot=\(token == nil ? 0 : 1)")
                    continue
                }
                guard (200..<300).contains(status) else {
                    throw NSError(domain: "MDMMuxer", code: status, userInfo: [
                        NSLocalizedDescriptionKey: "Segment HTTP \(status)."
                    ])
                }
                guard !data.isEmpty else {
                    throw NSError(domain: "MDMMuxer", code: status, userInfo: [
                        NSLocalizedDescriptionKey: "Segment kosong."
                    ])
                }
                try handle.write(contentsOf: data)
                offset += Int64(data.count)
                if status == 200 {
                    total = offset
                } else if total < 0,
                          let range = http?.value(forHTTPHeaderField: "Content-Range"),
                          let slash = range.lastIndex(of: "/"),
                          let parsed = Int64(range[range.index(after: slash)...]) {
                    total = parsed
                }
                attempt = 0
                onBytes?(offset)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                attempt += 1
                if attempt > maxRetries { throw error }
                try await Task.sleep(nanoseconds: 800_000_000)
            }
        }
        MDMLog("[DL] track selesai bytes=\(offset) host=\(currentURL.host ?? "-") pot=\(token == nil ? 0 : 1)")
    }

    /// Combines a video-only file and an audio-only file into one
    /// .mp4 at `outputFile` (which must not exist yet). Pass nil
    /// audio to just rewrap the video.
    static func mux(videoFile: URL, audioFile: URL?, outputFile: URL) async throws {
        let videoAsset = AVURLAsset(url: videoFile)
        let duration = try await videoAsset.load(.duration)
        guard duration.seconds > 0 else {
            throw NSError(domain: "MDMMuxer", code: 0, userInfo: [NSLocalizedDescriptionKey: "Video DASH kosong."])
        }
        let composition = AVMutableComposition()
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first,
              let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "MDMMuxer", code: 0, userInfo: [NSLocalizedDescriptionKey: "Track video DASH tidak ditemukan."])
        }
        compVideo.preferredTransform = try await videoTrack.load(.preferredTransform)
        try compVideo.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: videoTrack, at: .zero)
        if let audioFile {
            let audioAsset = AVURLAsset(url: audioFile)
            let audioDuration = try await audioAsset.load(.duration)
            let usable = CMTimeMinimum(duration, audioDuration)
            if usable.seconds > 0,
               let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first,
               let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try compAudio.insertTimeRange(CMTimeRange(start: .zero, duration: usable), of: audioTrack, at: .zero)
            }
        }
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "MDMMuxer", code: 0, userInfo: [NSLocalizedDescriptionKey: "Export video tidak tersedia."])
        }
        exporter.shouldOptimizeForNetworkUse = true
        try await exporter.export(to: outputFile, as: .mp4)
    }
}
