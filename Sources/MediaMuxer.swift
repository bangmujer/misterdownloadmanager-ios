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
    /// only — other CDNs are untouched.
    static func downloadFile(url: URL, referer: String?, userAgent: String, poToken: String? = nil) async throws -> URL {
        var request = URLRequest(url: url.appendingPoToken(poToken), timeoutInterval: 180)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let referer, !referer.isEmpty { request.setValue(referer, forHTTPHeaderField: "Referer") }
        let (tempURL, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            MDMLog("[DL] muxfetch status=\((response as? HTTPURLResponse)?.statusCode ?? -1) host=\(url.host ?? "-")")
            throw NSError(domain: "MDMMuxer", code: 0, userInfo: [NSLocalizedDescriptionKey: "Gagal mengunduh track DASH."])
        }
        return tempURL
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
            if let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first,
               let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try compAudio.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: audioTrack, at: .zero)
            }
        }
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "MDMMuxer", code: 0, userInfo: [NSLocalizedDescriptionKey: "Export video tidak tersedia."])
        }
        exporter.outputURL = outputFile
        exporter.outputFileType = .mp4
        await exporter.export()
        guard exporter.status == .completed else {
            throw exporter.error ?? NSError(domain: "MDMMuxer", code: 0, userInfo: [NSLocalizedDescriptionKey: "Gagal menggabung video + audio."])
        }
    }
}
