import AVFoundation
import Foundation

// Mux video+audio (AVFoundation passthrough, fallback re-encode H.264)
// — disalin dari Sources/Downloads/MediaMuxer.swift app iOS, HANYA bagian
// mux-nya. Bagian unduh (downloadFile/downloadTrack) TIDAK ikut karena
// butuh PoTokenService — unduhan di sini sudah ditangani
// NativeSegmentedDownloader. AVFoundation tersedia di macOS 14.
enum NativeMediaMuxer {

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
    @MainActor static func transcodeMux(videoFile: URL, audioFile: URL?, outputFile: URL) async throws {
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
        let progressTask = Task { @MainActor in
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
