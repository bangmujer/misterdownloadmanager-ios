import Foundation
import AVFoundation

/// Media engine (v1.0.99): save a direct media file, or download an HLS
/// playlist's segments and remux them into one .mp4. Shares the engine
/// between the power-browser "Unduh video yang diputar" and the forensics
/// "Simpan media" action. DRM/encrypted segments cannot be saved.
@MainActor
enum MediaEngine {
    static func saveDirect(url: URL, headers: [String: String], fileName: String? = nil) async throws -> URL {
        let data = try await fetch(url: url, headers: headers)
        let name = DownloadStore.cleanFileName(fileName ?? url.lastPathComponent)
        let dest = DownloadStore.downloadsDirectory().appendingPathComponent(name.isEmpty ? "media" : name)
        try FileManager.default.createDirectory(at: DownloadStore.downloadsDirectory(), withIntermediateDirectories: true)
        try data.write(to: dest)
        return dest
    }

    static func saveHLS(playlistURL: URL, headers: [String: String], fileName: String? = nil, progress: ((Double) -> Void)? = nil) async throws -> URL {
        let playlistData = try await fetch(url: playlistURL, headers: headers)
        guard let playlist = String(data: playlistData, encoding: .utf8) else {
            throw NSError(domain: "MediaEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "Playlist bukan teks."])
        }
        let segments = segmentURLs(playlist: playlist, base: playlistURL)
        guard !segments.isEmpty else {
            throw NSError(domain: "MediaEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Tidak ada segmen di playlist ini (mungkin live tanpa ujung atau terenkripsi)."])
        }
        if playlist.contains("#EXT-X-KEY") {
            throw NSError(domain: "MediaEngine", code: 3, userInfo: [NSLocalizedDescriptionKey: "Playlist terenkripsi (EXT-X-KEY) — tidak bisa diunduh."])
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ts")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: tmp) else {
            throw NSError(domain: "MediaEngine", code: 4, userInfo: [NSLocalizedDescriptionKey: "Tidak bisa membuat file sementara."])
        }
        defer { try? handle.close() }
        for (i, seg) in segments.prefix(2000).enumerated() {
            let data = try await fetch(url: seg, headers: headers)
            handle.write(data)
            progress?(Double(i + 1) / Double(min(segments.count, 2000)))
        }
        try? handle.close()
        let base = (fileName ?? playlistURL.deletingPathExtension().lastPathComponent)
        let clean = DownloadStore.cleanFileName(base.isEmpty ? "video" : base)
        let out = DownloadStore.downloadsDirectory().appendingPathComponent(clean + ".mp4")
        try FileManager.default.createDirectory(at: DownloadStore.downloadsDirectory(), withIntermediateDirectories: true)
        if (try? await remux(tsFile: tmp, output: out)) == true {
            try? FileManager.default.removeItem(at: tmp)
            return out
        }
        let tsOut = DownloadStore.downloadsDirectory().appendingPathComponent(clean + ".ts")
        try? FileManager.default.removeItem(at: tsOut)
        try FileManager.default.moveItem(at: tmp, to: tsOut)
        return tsOut
    }

    private static func fetch(url: URL, headers: [String: String]) async throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 60)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "MediaEngine", code: 5, userInfo: [NSLocalizedDescriptionKey: "HTTP " + String((resp as? HTTPURLResponse)?.statusCode ?? 0) + " dari " + url.absoluteString])
        }
        return data
    }

    private static func segmentURLs(playlist: String, base: URL) -> [URL] {
        var out: [URL] = []
        for raw in playlist.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if let u = URL(string: line, relativeTo: base)?.absoluteURL { out.append(u) }
        }
        return out
    }

    private static func remux(tsFile: URL, output: URL) async throws -> Bool {
        let asset = AVAsset(url: tsFile)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else { return false }
        session.outputURL = output
        session.outputFileType = .mp4
        try? FileManager.default.removeItem(at: output)
        try await session.export()
        return session.status == .completed
    }
}
