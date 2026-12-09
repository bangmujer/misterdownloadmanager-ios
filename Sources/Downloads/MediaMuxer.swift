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
    static func downloadFile(url: URL, referer: String?, userAgent: String, poToken: String? = nil, videoID: String? = nil, onProgress: ((Double) -> Void)? = nil) async throws -> URL {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tmp")
        let mime = try await downloadTrack(url: url, videoID: videoID, referer: referer, userAgent: userAgent, poToken: poToken, destination: tmp, onBytes: onProgress.map { report in { (bytes: Int64, total: Int64) in if total > 0 { report(Double(bytes) / Double(total)) } } })
        // AVFoundation identifies a file's container from its
        // extension: a ".tmp" track throws "Tidak Dapat Membuka"
        // (cannotOpen) on load even when the bytes are a perfectly
        // valid MP4 — that is why every download-time mux failed
        // while the manual merge (real .mp4/.m4a files) worked.
        // Rename the finished track to the extension matching the
        // response MIME type before returning it.
        let ext: String
        switch mime {
        case "video/mp4": ext = "mp4"
        case "audio/mp4": ext = "m4a"
        case "video/webm", "audio/webm": ext = "webm"
        default: ext = "mp4"
        }
        let destination = tmp.deletingPathExtension().appendingPathExtension(ext)
        try FileManager.default.moveItem(at: tmp, to: destination)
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
    /// Downloads one track; returns the MIME type of the last
    /// non-error response (e.g. "video/mp4"), so the caller can
    /// give the finished file its real extension.
    static func downloadTrack(
        url: URL,
        videoID: String?,
        referer: String?,
        userAgent: String,
        poToken: String?,
        destination: URL,
        onBytes: ((Int64, Int64) -> Void)?
    ) async throws -> String? {
        let chunk: Int64 = 1_048_576
        let maxRetries = 3
        var currentURL = url
        var token = poToken
        var refreshed = false
        var offset: Int64 = 0
        var total: Int64 = -1
        var attempt = 0
        var mimeType: String?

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
                // Unduhan ber-batas (audit v1.2.46 M2/M10): badan
                // ditulis daemon ke berkas temp di disk, respons
                // diperiksa DULU, baru isinya disalin ke handle —
                // server yang mengabaikan Range tidak lagi membuat
                // seluruh track masuk RAM, dan refresh 403 tidak
                // lagi menempelkan halaman error ke dalam track.
                let (tmpFile, response) = try await BoundedDownload.downloadToFile(session: Self.segmentSession, request: request)
                defer { try? FileManager.default.removeItem(at: tmpFile) }
                let http = response as? HTTPURLResponse
                if let m = http?.mimeType { mimeType = m }
                let status = http?.statusCode ?? -1

                if status == 403 || status == 410 {
                    guard !refreshed, let videoID, let itag = itag(of: currentURL),
                          let fresh = await YouTubeExtraction.freshURL(videoID: videoID, itag: itag),
                          let freshURL = URL(string: fresh) else {
                        MJRLog("[DL] segment status=\(status) host=\(currentURL.host ?? "-") menyerah")
                        throw NSError(domain: "MJRMuxer", code: status, userInfo: [
                            NSLocalizedDescriptionKey: "Signed URL ditolak (\(status))."
                        ])
                    }
                    refreshed = true
                    currentURL = freshURL
                    token = try? await PoTokenService.shared.token(for: videoID)
                    MJRLog("[DL] segment status=\(status) refresh pot=\(token == nil ? 0 : 1)")
                    continue
                }
                guard (200..<300).contains(status) else {
                    throw NSError(domain: "MJRMuxer", code: status, userInfo: [
                        NSLocalizedDescriptionKey: "Segment HTTP \(status)."
                    ])
                }
                // Posisi tulis eksplisit: retry setelah tulis gagal
                // tidak lagi menempel di posisi file yang salah.
                try handle.seek(toOffset: UInt64(offset))
                // 206 = Range ditepati: lebih dari yang diminta adalah
                // pelanggaran protokol, tolak sebelum tertulis. 200 =
                // server mengabaikan Range: seluruh badan adalah track.
                let written = try BoundedDownload.copyFileToHandle(tmpFile, handle: handle, maxBytes: status == 206 ? (end - offset + 1) : nil)
                guard written > 0 else {
                    throw NSError(domain: "MJRMuxer", code: status, userInfo: [
                        NSLocalizedDescriptionKey: "Segment kosong."
                    ])
                }
                offset += written
                if status == 200 {
                    total = offset
                } else if total < 0,
                          let range = http?.value(forHTTPHeaderField: "Content-Range"),
                          let slash = range.lastIndex(of: "/"),
                          let parsed = Int64(range[range.index(after: slash)...]) {
                    total = parsed
                }
                attempt = 0
                onBytes?(offset, total)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                attempt += 1
                if attempt > maxRetries { throw error }
                try await Task.sleep(nanoseconds: 800_000_000)
            }
        }
        MJRLog("[DL] track selesai bytes=\(offset) host=\(currentURL.host ?? "-") pot=\(token == nil ? 0 : 1)")
        return mimeType
    }

    /// Builds the video+audio composition shared by `mux` and
    /// `transcodeMux`: the video track (full duration) plus the audio
    /// track trimmed to the shorter of the two.
    private static func composition(videoFile: URL, audioFile: URL?) async throws -> AVMutableComposition {
        let videoAsset = AVURLAsset(url: videoFile)
        let duration = try await videoAsset.load(.duration)
        guard duration.seconds > 0 else {
            throw NSError(domain: "MJRMuxer", code: 0, userInfo: [NSLocalizedDescriptionKey: "Video DASH kosong."])
        }
        let composition = AVMutableComposition()
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first,
              let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "MJRMuxer", code: 0, userInfo: [NSLocalizedDescriptionKey: "Track video DASH tidak ditemukan."])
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
        return composition
    }

    /// Combines a video-only file and an audio-only file into one
    /// .mp4 at `outputFile` (which must not exist yet). Pass nil
    /// audio to just rewrap the video.
    static func mux(videoFile: URL, audioFile: URL?, outputFile: URL) async throws {
        let composition = try await composition(videoFile: videoFile, audioFile: audioFile)
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "MJRMuxer", code: 0, userInfo: [NSLocalizedDescriptionKey: "Export video tidak tersedia."])
        }
        exporter.shouldOptimizeForNetworkUse = true
        try await exporter.export(to: outputFile, as: .mp4)
    }

    /// Merges video + audio, transcoding the video to H.264 when the
    /// passthrough mux cannot carry it (VP9/AV1 video cannot go into
    /// an MP4 container). Tries passthrough first (fast, no quality
    /// loss); on failure, re-encodes the video to H.264 at source
    /// resolution (slower — minutes for a long 1080p video — small
    /// quality loss). Throws when neither works — e.g. when
    /// AVFoundation cannot even decode the input (some devices lack
    /// a VP9/AV1 decoder) — and the caller falls back to two
    /// separate files, as before.
    static func muxOrTranscode(videoFile: URL, audioFile: URL?, outputFile: URL) async throws {
        do {
            try await mux(videoFile: videoFile, audioFile: audioFile, outputFile: outputFile)
        } catch {
            MJRLog("[YT] mux passthrough gagal: \(error.localizedDescription), coba remux ke H.264")
            try await transcodeMux(videoFile: videoFile, audioFile: audioFile, outputFile: outputFile)
        }
    }

    /// Re-encodes the video track to H.264 (highest quality, source
    /// resolution) and copies the audio into one .mp4.
    static func transcodeMux(videoFile: URL, audioFile: URL?, outputFile: URL) async throws {
        let composition = try await composition(videoFile: videoFile, audioFile: audioFile)
        // Only presets the device can actually run for this asset:
        // when AVFoundation cannot decode the input (no VP9/AV1
        // decoder on this device) the list is empty and the remux
        // is skipped instead of failing mid-export.
        let presets = AVAssetExportSession.exportPresets(compatibleWith: composition)
        guard presets.contains(AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "MJRMuxer", code: 0, userInfo: [NSLocalizedDescriptionKey: "Perangkat ini tidak bisa membaca codec video ini (tidak ada decoder VP9/AV1)."])
        }
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "MJRMuxer", code: 0, userInfo: [NSLocalizedDescriptionKey: "Export video tidak tersedia."])
        }
        exporter.shouldOptimizeForNetworkUse = true
        MJRLog("[YT] remux mulai (VP9/AV1 → H.264, resolusi asli)")
        let progressTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                MJRLog("[YT] remux progres=\(Int(exporter.progress * 100))%")
            }
        }
        do {
            try await exporter.export(to: outputFile, as: .mp4)
        } catch {
            progressTask.cancel()
            throw error
        }
        progressTask.cancel()
        MJRLog("[YT] remux selesai")
    }
}
