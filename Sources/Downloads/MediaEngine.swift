import Foundation
import AVFoundation
import CommonCrypto

/// Media engine (v1.0.99): save a direct media file, or download an HLS
/// playlist's segments and remux them into one .mp4. Shares the engine
/// between the power-browser "Unduh video yang diputar" and the forensics
/// "Simpan media" action. ClearKey AES-128 segments CAN be decrypted when
/// the key was captured (decryptKey); Widevine/FairPlay/PlayReady segments
/// cannot be decrypted — their keys never leave the CDM.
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

    /// Dekripsi satu segmen AES-128-CBC (item 23, ClearKey).
    static func decryptSegment(_ data: Data, key: Data, iv: Data) -> Data? {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var outLen = 0
        let outCapacity = out.count
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, key.count, ivPtr.baseAddress,
                                dataPtr.baseAddress, data.count, outPtr.baseAddress, outCapacity, &outLen)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLen
        return out
    }

    static func saveHLS(playlistURL: URL, headers: [String: String], fileName: String? = nil, progress: ((Double) -> Void)? = nil, decryptKey: Data? = nil) async throws -> URL {
        let playlistData = try await fetch(url: playlistURL, headers: headers)
        guard let playlist = String(data: playlistData, encoding: .utf8) else {
            throw NSError(domain: "MediaEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "Playlist bukan teks."])
        }
        let segments = segmentURLs(playlist: playlist, base: playlistURL)
        guard !segments.isEmpty else {
            throw NSError(domain: "MediaEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Tidak ada segmen di playlist ini (mungkin live tanpa ujung atau terenkripsi)."])
        }
        if playlist.contains("#EXT-X-KEY") && decryptKey == nil {
            throw NSError(domain: "MediaEngine", code: 3, userInfo: [NSLocalizedDescriptionKey: "Playlist terenkripsi (EXT-X-KEY) — tidak bisa diunduh tanpa kunci."])
        }
        // IV dari playlist (EXT-X-KEY); kalau tidak ada, default HLS =
        // nomor urut segmen sebagai 16 byte big-endian.
        let playlistIV: Data? = {
            let ivHex = WebForensics.parseM3U8(body: playlist, url: playlistURL)?.drmKeyIV ?? ""
            let clean = ivHex.hasPrefix("0x") ? String(ivHex.dropFirst(2)) : ivHex
            return clean.isEmpty ? nil : Data(hexString: clean)
        }()
        func ivForSegment(_ index: Int) -> Data {
            if let iv = playlistIV { return iv }
            var bytes = [UInt8](repeating: 0, count: 16)
            for i in 0..<8 { bytes[15 - i] = UInt8((index >> (i * 8)) & 0xFF) }
            return Data(bytes)
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ts")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: tmp) else {
            throw NSError(domain: "MediaEngine", code: 4, userInfo: [NSLocalizedDescriptionKey: "Tidak bisa membuat file sementara."])
        }
        defer { try? handle.close() }
        for (i, seg) in segments.prefix(2000).enumerated() {
            let data = try await fetch(url: seg, headers: headers)
            if let key = decryptKey {
                guard let plain = decryptSegment(data, key: key, iv: ivForSegment(i)) else {
                    throw NSError(domain: "MediaEngine", code: 5, userInfo: [NSLocalizedDescriptionKey: "Gagal mendekripsi segmen ke-\(i + 1) — kunci atau IV salah."])
                }
                handle.write(plain)
            } else {
                handle.write(data)
            }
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
