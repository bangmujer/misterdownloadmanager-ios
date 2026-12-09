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
        // Streaming ke disk (audit v1.2.46 M2): badan respons tidak
        // pernah ditampung di RAM — berkas media besar langsung
        // mengalir ke berkas tujuan lewat berkas temp.
        var req = URLRequest(url: url, timeoutInterval: 60)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (tmpFile, response) = try await BoundedDownload.downloadToFile(session: URLSession.shared, request: req)
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "MediaEngine", code: 5, userInfo: [NSLocalizedDescriptionKey: "HTTP " + String((response as? HTTPURLResponse)?.statusCode ?? 0) + " dari host " + (url.host ?? "-")])
        }
        let name = DownloadStore.cleanFileName(fileName ?? url.lastPathComponent)
        let dest = DownloadStore.downloadsDirectory().appendingPathComponent(name.isEmpty ? "media" : name)
        try FileManager.default.createDirectory(at: DownloadStore.downloadsDirectory(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmpFile, to: dest)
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
        // Playlist master (daftar varian #EXT-X-STREAM-INF) diikuti
        // sampai ke playlist media (maks. 3 lompatan): varian dengan
        // BANDWIDTH terbesar dipilih. Sebelumnya varian .m3u8 ikut
        // digabung sebagai "segmen" dan menghasilkan berkas sampah.
        var currentPlaylistURL = playlistURL
        var playlist = ""
        for _ in 0..<3 {
            let playlistData = try await fetch(url: currentPlaylistURL, headers: headers)
            guard let text = String(data: playlistData, encoding: .utf8) else {
                throw NSError(domain: "MediaEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "Playlist bukan teks."])
            }
            playlist = text
            if text.contains("#EXT-X-STREAM-INF"), let variant = variantPlaylistURL(playlist: text, base: currentPlaylistURL) {
                currentPlaylistURL = variant
                continue
            }
            break
        }
        guard !playlist.contains("#EXT-X-STREAM-INF") else {
            throw NSError(domain: "MediaEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Playlist master (daftar varian) tidak dapat diselesaikan ke playlist media."])
        }
        let segments = segmentURLs(playlist: playlist, base: currentPlaylistURL)
        guard !segments.isEmpty else {
            throw NSError(domain: "MediaEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Tidak ada segmen di playlist ini (mungkin live tanpa ujung atau terenkripsi)."])
        }
        // METHOD=NONE berarti TIDAK terenkripsi — jangan tolak
        // playlist-nya. Hanya KEY dengan METHOD selain NONE yang
        // butuh kunci.
        let hasRealKey = playlist.components(separatedBy: "\n").contains { line in
            line.hasPrefix("#EXT-X-KEY") && !line.contains("METHOD=NONE")
        }
        if hasRealKey && decryptKey == nil {
            throw NSError(domain: "MediaEngine", code: 3, userInfo: [NSLocalizedDescriptionKey: "Playlist terenkripsi (EXT-X-KEY) — tidak bisa diunduh tanpa kunci."])
        }
        let needsDecrypt = hasRealKey && decryptKey != nil
        // IV dari playlist (EXT-X-KEY); kalau tidak ada, default HLS =
        // nomor urut segmen sebagai 16 byte big-endian.
        let playlistIV: Data? = {
            let ivHex = WebForensics.parseM3U8(body: playlist, url: currentPlaylistURL)?.drmKeyIV ?? ""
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
        do {
            // Tanpa batas 2000 segmen: video panjang tidak lagi
            // terpotong diam-diam. Setiap segmen di-retry 3x, tulis
            // throwing (disk penuh terdeteksi), dan berkas temp
            // dibersihkan kalau gagal di tengah jalan.
            for (i, seg) in segments.enumerated() {
                var lastError: Error?
                var data: Data?
                for attempt in 0..<3 {
                    do {
                        data = try await fetch(url: seg, headers: headers)
                        break
                    } catch {
                        lastError = error
                        if attempt < 2 { try? await Task.sleep(nanoseconds: 500_000_000) }
                    }
                }
                guard let segData = data else { throw lastError ?? NSError(domain: "MediaEngine", code: 6, userInfo: [NSLocalizedDescriptionKey: "Segmen ke-\(i + 1) gagal diunduh."]) }
                if needsDecrypt, let key = decryptKey {
                    guard let plain = decryptSegment(segData, key: key, iv: ivForSegment(i)) else {
                        throw NSError(domain: "MediaEngine", code: 5, userInfo: [NSLocalizedDescriptionKey: "Gagal mendekripsi segmen ke-\(i + 1) — kunci atau IV salah."])
                    }
                    try handle.write(contentsOf: plain)
                } else {
                    try handle.write(contentsOf: segData)
                }
                progress?(Double(i + 1) / Double(segments.count))
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        try? handle.close()
        let base = (fileName ?? currentPlaylistURL.deletingPathExtension().lastPathComponent)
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

    /// URL playlist varian dengan BANDWIDTH terbesar dari playlist
    /// master, atau nil kalau tidak ada varian yang dapat diurai.
    private static func variantPlaylistURL(playlist: String, base: URL) -> URL? {
        var bestBandwidth = -1
        var bestURL: URL?
        var pendingBandwidth = 0
        var awaitingURL = false
        for raw in playlist.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                pendingBandwidth = 0
                for part in line.split(separator: ",") {
                    let kv = part.split(separator: "=", maxSplits: 1)
                    if kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces) == "BANDWIDTH", let bw = Int(kv[1]) {
                        pendingBandwidth = bw
                    }
                }
                awaitingURL = true
            } else if awaitingURL, !line.isEmpty, !line.hasPrefix("#") {
                if let u = URL(string: line, relativeTo: base)?.absoluteURL, pendingBandwidth >= bestBandwidth {
                    bestBandwidth = pendingBandwidth
                    bestURL = u
                }
                awaitingURL = false
            }
        }
        return bestURL
    }

    /// Ambil satu respons kecil (playlist/segmen HLS) dengan batas
    /// 64 MB: badan yang melebihi batas dibatalkan sebelum menumpuk
    /// di RAM. Pesan error hanya menyebut host, bukan URL utuh yang
    /// bisa bertanda tangan (audit v1.2.46 M8).
    private static func fetch(url: URL, headers: [String: String]) async throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 60)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let delegate = CappedBodyDelegate(limit: 64_000_000)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, resp) = try await delegate.run(session: session, request: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "MediaEngine", code: 5, userInfo: [NSLocalizedDescriptionKey: "HTTP " + String((resp as? HTTPURLResponse)?.statusCode ?? 0) + " dari host " + (url.host ?? "-")])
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

/// Delegate ambil-badan ber-batas: mengumpulkan respons sampai
/// `limit`, lalu membatalkan transfer. Melampaui batas = error,
/// bukan badan raksasa di RAM.
private final class CappedBodyDelegate: NSObject, URLSessionDataDelegate {
    private let limit: Int
    private var data = Data()
    private var response: URLResponse?
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var overLimit = false

    init(limit: Int) { self.limit = limit }

    func run(session: URLSession, request: URLRequest) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, URLResponse), Error>) in
            self.continuation = cont
            session.dataTask(with: request).resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        self.response = response
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if overLimit { return }
        if self.data.count + data.count > limit {
            overLimit = true
            dataTask.cancel()
            return
        }
        self.data.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let cont = continuation else { return }
        continuation = nil
        if overLimit {
            cont.resume(throwing: NSError(domain: "MediaEngine", code: 7, userInfo: [NSLocalizedDescriptionKey: "Respons melebihi batas 64 MB."]))
        } else if let resp = response {
            cont.resume(returning: (data, resp))
        } else {
            cont.resume(throwing: error ?? NSError(domain: "MediaEngine", code: 7, userInfo: [NSLocalizedDescriptionKey: "Gagal mengambil respons."]))
        }
    }
}
