import Foundation
import CommonCrypto

/// MEGA downloader (v1.0.100). Protocol reimplemented from the public
/// MEGA API as used by chanderlud/giga-grabber (Rust, MIT/Apache-2.0):
/// - file links: POST cs {"a":"g","g":1,"ssl":2,"p":handle}
/// - folder links: POST cs {"a":"f","c":1,"r":1} + share-key ECB decrypt
/// - file data: AES-128-CTR (IV = 8-byte nonce + 8 zero bytes)
/// - attributes: AES-128-CBC, zero IV, "MEGA" + JSON {"n": name}
/// Public links only — no account, no login. HTTP 509 = out of
/// bandwidth (MEGA's free quota); API errors surface their raw code.

enum MegaError: Error, LocalizedError {
    case invalidLink
    case badResponse
    case http(Int)
    case api(Int)
    case badKey
    case badAttrs
    case outOfBandwidth

    var errorDescription: String? {
        switch self {
        case .invalidLink: return "Link MEGA tidak valid."
        case .badResponse: return "Respons MEGA tidak bisa dibaca."
        case .http(let c): return "HTTP \(c) dari MEGA."
        case .api(let c): return "MEGA menolak: " + MegaError.apiMessage(c) + " (kode \(c))."
        case .badKey: return "Kunci link salah atau tidak lengkap."
        case .badAttrs: return "Nama file tidak bisa dibaca (kunci salah?)."
        case .outOfBandwidth: return "Kuota unduh MEGA habis (509) — coba lagi nanti."
        }
    }

    static func apiMessage(_ code: Int) -> String {
        switch code {
        case -9: return "link tidak ditemukan / kedaluwarsa"
        case -11: return "akses ditolak"
        case -13: return "link kedaluwarsa"
        case -16: return "kunci salah"
        case -17: return "link sudah dihapus"
        default: return "kesalahan API"
        }
    }
}

struct MegaNode: Identifiable {
    var id: String { handle }
    var handle: String
    var name: String
    var path: String
    var size: UInt64
    var aesKey: [UInt8]
    var aesIV: [UInt8]?
    var rootHandle: String
    var isStandaloneFile: Bool
}

/// AES-128 primitives over CommonCrypto (CryptoKit has no CTR/CBC/ECB).
enum MegaCrypto {
    static func base64URLDecode(_ s: String) -> [UInt8]? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        guard let data = Data(base64Encoded: t) else { return nil }
        return [UInt8](data)
    }

    /// One-shot AES-128 decrypt, ECB or CBC, no padding (data must be
    /// a multiple of 16 bytes).
    private static func decryptBlocks(key: [UInt8], iv: [UInt8]?, ecb: Bool, data: [UInt8]) -> [UInt8]? {
        guard data.count % 16 == 0, !data.isEmpty else { return nil }
        var out = [UInt8](repeating: 0, count: data.count)
        var moved = 0
        let outCapacity = out.count
        let options: CCOptions = ecb ? CCOptions(kCCOptionECBMode) : 0
        let status = key.withUnsafeBytes { keyPtr in
            data.withUnsafeBytes { dataPtr in
                out.withUnsafeMutableBytes { outPtr in
                    (iv ?? []).withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), options,
                            keyPtr.baseAddress, 16,
                            ecb ? nil : ivPtr.baseAddress,
                            dataPtr.baseAddress, data.count,
                            outPtr.baseAddress, outCapacity, &moved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess, moved == data.count else { return nil }
        return out
    }

    static func ecbDecrypt(key: [UInt8], data: [UInt8]) -> [UInt8]? {
        decryptBlocks(key: key, iv: nil, ecb: true, data: data)
    }

    static func cbcDecrypt(key: [UInt8], data: [UInt8]) -> [UInt8]? {
        decryptBlocks(key: key, iv: [UInt8](repeating: 0, count: 16), ecb: false, data: data)
    }

    /// Single-block AES-128 ECB encrypt (the CTR keystream primitive).
    private static func ecbEncryptBlock(key: [UInt8], block: [UInt8]) -> [UInt8]? {
        guard block.count == 16 else { return nil }
        var out = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status = key.withUnsafeBytes { keyPtr in
            block.withUnsafeBytes { blockPtr in
                out.withUnsafeMutableBytes { outPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                        keyPtr.baseAddress, 16, nil,
                        blockPtr.baseAddress, 16,
                        outPtr.baseAddress, 16, &moved
                    )
                }
            }
        }
        guard status == kCCSuccess, moved == 16 else { return nil }
        return out
    }

    /// AES-128-CTR XOR in place. Counter block = iv8 (8 bytes) + 64-bit
    /// big-endian block index — the same layout as Ctr128BE with
    /// iv_block[..8] = iv8. `startOffset` lets a resume pick up
    /// mid-stream without re-decrypting from zero.
    static func ctrXOR(key: [UInt8], iv8: [UInt8], startOffset: UInt64, data: inout [UInt8]) {
        guard key.count == 16, iv8.count == 8, !data.isEmpty else { return }
        var blockIndex = startOffset / 16
        var streamPos = Int(startOffset % 16)
        var offset = 0
        while offset < data.count {
            var counter = [UInt8](repeating: 0, count: 16)
            counter[0..<8] = iv8[0..<8]
            var be = blockIndex.bigEndian
            withUnsafeBytes(of: &be) { bytes in
                for i in 0..<8 { counter[8 + i] = bytes[i] }
            }
            guard let keystream = ecbEncryptBlock(key: key, block: counter) else { return }
            let take = min(16 - streamPos, data.count - offset)
            for i in 0..<take { data[offset + i] ^= keystream[streamPos + i] }
            offset += take
            streamPos = 0
            blockIndex += 1
        }
    }

    /// "MEGA" + JSON {"n": name}, NUL-padded, AES-CBC decrypted.
    static func decryptAttrs(key: [UInt8], attrB64: String) -> String? {
        guard let raw = base64URLDecode(attrB64),
              let plain = cbcDecrypt(key: key, data: raw),
              plain.count >= 4,
              plain[0] == 0x4D, plain[1] == 0x45, plain[2] == 0x47, plain[3] == 0x41 else { return nil }
        var end = 4
        while end < plain.count && plain[end] != 0 { end += 1 }
        let json = Data(plain[4..<end])
        guard let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let name = obj["n"] as? String else { return nil }
        return name
    }
}

enum MegaClient {
    static let scheme = "https"
    static let apiHost = ["g", "api", "mega", "co", "nz"].joined(separator: ".")
    static let megaHost = ["mega", "nz"].joined(separator: ".")
    static var apiOrigin: String { scheme + "://" + apiHost + "/" }
    static var megaPrefix: String { scheme + "://" + megaHost + "/" }
    // 1 MB chunks (was 8 MB): a file <= 8 MB used to be a single chunk, so
    // progress stayed 0% until the whole file arrived — on a slow link that
    // reads as "download ga work". 1 MB also fails fast per chunk and
    // resumes finer. Same 1 MB pattern as MediaMuxer (v1.1.1).
    private static let chunkSize: UInt64 = 1 * 1024 * 1024

    struct ResolvedLink {
        var isFolder: Bool
        var files: [MegaNode]
    }

    // MARK: - Resolve

    static func resolve(link: String) async throws -> ResolvedLink {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(megaPrefix) else { throw MegaError.invalidLink }
        let payload = String(text.dropFirst(megaPrefix.count))
        let parts = payload.split(separator: "/", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { throw MegaError.invalidLink }
        let kind = parts[0]
        guard kind == "file" || kind == "folder" else { throw MegaError.invalidLink }
        let rest = parts[1]
        guard let hash = rest.firstIndex(of: "#") else { throw MegaError.invalidLink }
        let handle = String(rest[..<hash])
        let keyPart = String(rest[rest.index(after: hash)...]).split(separator: "/").first.map(String.init) ?? ""
        guard !handle.isEmpty,
              let keyBytes = MegaCrypto.base64URLDecode(keyPart) else { throw MegaError.invalidLink }
        if kind == "file" {
            guard keyBytes.count == 32 else { throw MegaError.badKey }
            return ResolvedLink(isFolder: false, files: [try await resolveFile(handle: handle, keyBytes: keyBytes)])
        } else {
            guard keyBytes.count == 16 else { throw MegaError.badKey }
            return ResolvedLink(isFolder: true, files: try await resolveFolder(handle: handle, keyBytes: keyBytes))
        }
    }

    private static func resolveFile(handle: String, keyBytes: [UInt8]) async throws -> MegaNode {
        let values = try await cs(body: [["a": "g", "g": 1, "ssl": 2, "p": handle]])
        guard let first = values.first else { throw MegaError.badResponse }
        if let code = first as? Int { throw MegaError.api(code) }
        guard let obj = first as? [String: Any],
              let attr = obj["at"] as? String,
              let size = obj["s"] as? UInt64 else { throw MegaError.badResponse }
        var key = keyBytes
        unmerge(&key)
        let aesKey = Array(key[0..<16])
        let aesIV = Array(key[16..<24])
        guard let name = MegaCrypto.decryptAttrs(key: aesKey, attrB64: attr) else { throw MegaError.badAttrs }
        return MegaNode(handle: handle, name: name, path: name, size: size, aesKey: aesKey, aesIV: aesIV, rootHandle: handle, isStandaloneFile: true)
    }

    private static func resolveFolder(handle: String, keyBytes: [UInt8]) async throws -> [MegaNode] {
        let rootKey = keyBytes
        let values = try await cs(body: [["a": "f", "c": 1, "r": 1]], rootHandle: handle)
        guard let first = values.first else { throw MegaError.badResponse }
        if let code = first as? Int { throw MegaError.api(code) }
        guard let obj = first as? [String: Any],
              let rawNodes = obj["f"] as? [[String: Any]] else { throw MegaError.badResponse }
        var shareKeys: [String: [UInt8]] = [handle: rootKey]
        for entry in (obj["ok"] as? [[String: Any]] ?? []) {
            if let h = entry["h"] as? String, let k = entry["k"] as? String,
               let decoded = MegaCrypto.base64URLDecode(k), decoded.count == 16,
               let plain = MegaCrypto.ecbDecrypt(key: rootKey, data: decoded) {
                shareKeys[h] = plain
            }
        }
        for entry in rawNodes {
            if let h = entry["h"] as? String, let sk = entry["sk"] as? String,
               let decoded = MegaCrypto.base64URLDecode(sk), decoded.count == 16,
               let plain = MegaCrypto.ecbDecrypt(key: rootKey, data: decoded) {
                shareKeys[h] = plain
            }
        }
        var orderedHandles = shareKeys.keys.sorted()
        if let rootIdx = orderedHandles.firstIndex(of: handle) { orderedHandles.swapAt(0, rootIdx) }
        struct RawNode {
            var handle: String
            var kind: Int
            var attr: String
            var parent: String?
            var keyField: String?
            var size: UInt64
        }
        var rawList: [RawNode] = []
        for entry in rawNodes {
            guard let h = entry["h"] as? String,
                  let t = entry["t"] as? Int,
                  let a = entry["a"] as? String else { continue }
            rawList.append(RawNode(
                handle: h, kind: t, attr: a,
                parent: entry["p"] as? String,
                keyField: entry["k"] as? String,
                size: (entry["s"] as? UInt64) ?? 0
            ))
        }
        var folderNames: [String: String] = [:]
        var files: [MegaNode] = []
        let parentOf: [String: String?] = Dictionary(uniqueKeysWithValues: rawList.map { ($0.handle, $0.parent) })
        for raw in rawList where raw.kind == 1 {
            guard let keyField = raw.keyField,
                  let (_, name) = tryFolderKey(keyField: keyField, attr: raw.attr, shareKeys: shareKeys, orderedHandles: orderedHandles) else { continue }
            folderNames[raw.handle] = name
        }
        for raw in rawList where raw.kind == 0 {
            guard let keyField = raw.keyField,
                  let (aesKey, aesIV, name) = tryFileKey(keyField: keyField, attr: raw.attr, shareKeys: shareKeys, orderedHandles: orderedHandles) else { continue }
            var node = MegaNode(handle: raw.handle, name: name, path: name, size: raw.size, aesKey: aesKey, aesIV: aesIV, rootHandle: handle, isStandaloneFile: false)
            var parts = [name]
            var p = parentOf[raw.handle] ?? nil
            var guardCount = 0
            while let ph = p, let folderName = folderNames[ph], guardCount < 20 {
                parts.insert(folderName, at: 0)
                p = parentOf[ph] ?? nil
                guardCount += 1
            }
            node.path = parts.joined(separator: "/")
            files.append(node)
        }
        return files.sorted { $0.path.lowercased() < $1.path.lowercased() }
    }

    /// Candidates from a node key field ("handle:base64/handle:base64"):
    /// exact-handle share key first, then every share key (root first).
    /// Each candidate is validated by decrypting the node's attributes.
    private static func candidates(keyField: String, shareKeys: [String: [UInt8]], orderedHandles: [String]) -> [[UInt8]] {
        let entries: [(String, String)] = keyField.split(separator: "/").compactMap { part in
            let kv = part.split(separator: ":", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { return nil }
            return (kv[0], kv[1])
        }
        var out: [[UInt8]] = []
        var seen = Set<[UInt8]>()
        func add(_ plain: [UInt8]) {
            if seen.insert(plain).inserted { out.append(plain) }
        }
        for (h, b64) in entries {
            guard let share = shareKeys[h],
                  let decoded = MegaCrypto.base64URLDecode(b64),
                  (decoded.count == 16 || decoded.count == 32),
                  let plain = MegaCrypto.ecbDecrypt(key: share, data: decoded) else { continue }
            add(plain)
        }
        for (_, b64) in entries {
            guard let decoded = MegaCrypto.base64URLDecode(b64),
                  (decoded.count == 16 || decoded.count == 32) else { continue }
            for h in orderedHandles {
                guard let share = shareKeys[h],
                      let plain = MegaCrypto.ecbDecrypt(key: share, data: decoded) else { continue }
                add(plain)
            }
        }
        return out
    }

    private static func tryFileKey(keyField: String, attr: String, shareKeys: [String: [UInt8]], orderedHandles: [String]) -> ([UInt8], [UInt8], String)? {
        for plain in candidates(keyField: keyField, shareKeys: shareKeys, orderedHandles: orderedHandles) {
            guard plain.count == 32 else { continue }
            var key = plain
            unmerge(&key)
            let aesKey = Array(key[0..<16])
            let aesIV = Array(key[16..<24])
            if let name = MegaCrypto.decryptAttrs(key: aesKey, attrB64: attr) {
                return (aesKey, aesIV, name)
            }
        }
        return nil
    }

    private static func tryFolderKey(keyField: String, attr: String, shareKeys: [String: [UInt8]], orderedHandles: [String]) -> ([UInt8], String)? {
        for plain in candidates(keyField: keyField, shareKeys: shareKeys, orderedHandles: orderedHandles) {
            guard plain.count == 16 else { continue }
            if let name = MegaCrypto.decryptAttrs(key: plain, attrB64: attr) {
                return (plain, name)
            }
        }
        return nil
    }

    /// XOR the first 16 bytes with the second 16 (undo merged key+MAC).
    private static func unmerge(_ key: inout [UInt8]) {
        guard key.count >= 32 else { return }
        for i in 0..<16 { key[i] ^= key[16 + i] }
    }

    // MARK: - Download

    static func downloadURL(for node: MegaNode) async throws -> (URL, UInt64) {
        let body: [[String: Any]] = node.isStandaloneFile
            ? [["a": "g", "g": 1, "ssl": 2, "p": node.handle]]
            : [["a": "g", "g": 1, "ssl": 2, "n": node.handle]]
        let values = try await cs(body: body, rootHandle: node.isStandaloneFile ? nil : node.rootHandle)
        guard let first = values.first else { throw MegaError.badResponse }
        if let code = first as? Int { throw MegaError.api(code) }
        guard let obj = first as? [String: Any],
              let urlString = obj["g"] as? String,
              let url = URL(string: urlString),
              let size = obj["s"] as? UInt64 else { throw MegaError.badResponse }
        return (url, size)
    }

    /// Download + decrypt to `dest`, in 1 MB ranged chunks, resuming
    /// from a partial file (rewound to the last 16-byte boundary).
    /// Progress is 0...1.
    static func download(node: MegaNode, to dest: URL, progress: ((Double) -> Void)? = nil) async throws -> URL {
        let (url, size) = try await downloadURL(for: node)
        guard let iv8 = node.aesIV else { throw MegaError.badKey }
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        var resumeFrom: UInt64 = 0
        if let attrs = try? fm.attributesOfItem(atPath: dest.path),
           let existing = attrs[.size] as? UInt64, existing > 0, existing < size {
            resumeFrom = (existing / 16) * 16
        } else if (try? fm.attributesOfItem(atPath: dest.path)) != nil {
            try? fm.removeItem(at: dest)
        }
        if !fm.fileExists(atPath: dest.path) { fm.createFile(atPath: dest.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: dest) else { throw MegaError.badResponse }
        defer { try? handle.close() }
        try handle.seek(toOffset: resumeFrom)
        var offset = resumeFrom
        var retries = 0
        while offset < size {
            let end = min(offset + chunkSize - 1, size - 1)
            var req = URLRequest(url: url, timeoutInterval: 120)
            req.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            do {
                // Unduhan ber-batas (audit v1.2.46 M2/M9): badan ke
                // berkas temp di disk, respons diperiksa DULU.
                // Request ber-Range HANYA menerima 206 dengan
                // Content-Range yang cocok — 200 berarti server
                // mengabaikan Range dan byte-nya akan didekripsi
                // dengan offset CTR yang salah (kecuali offset 0,
                // di mana 200 memang mulai dari awal).
                let (tmpFile, response) = try await BoundedDownload.downloadToFile(session: URLSession.shared, request: req)
                defer { try? FileManager.default.removeItem(at: tmpFile) }
                guard let http = response as? HTTPURLResponse else { throw MegaError.badResponse }
                if http.statusCode == 509 { throw MegaError.outOfBandwidth }
                guard http.statusCode == 206 || (http.statusCode == 200 && offset == 0) else { throw MegaError.http(http.statusCode) }
                if http.statusCode == 206, let cr = http.value(forHTTPHeaderField: "Content-Range") {
                    // "bytes <start>-<end>/<total>"
                    let head = cr.split(separator: " ").last ?? ""
                    let startText = head.split(separator: "-").first ?? ""
                    guard let rangeStart = UInt64(startText), rangeStart == offset else { throw MegaError.badResponse }
                }
                // Dekripsi streaming per 256 KB dari berkas temp:
                // tulis throwing ke posisi eksplisit, jadi tulis
                // yang gagal tidak pernah diam-diam hilang.
                let source = try FileHandle(forReadingFrom: tmpFile)
                defer { try? source.close() }
                try handle.seek(toOffset: offset)
                var chunkBytes: UInt64 = 0
                let wanted = end - offset + 1
                while chunkBytes < wanted {
                    let piece = try source.read(upToCount: 256 * 1024) ?? Data()
                    if piece.isEmpty { break }
                    if chunkBytes + UInt64(piece.count) > wanted {
                        throw MegaError.badResponse
                    }
                    var bytes = [UInt8](piece)
                    MegaCrypto.ctrXOR(key: node.aesKey, iv8: iv8, startOffset: offset + chunkBytes, data: &bytes)
                    try handle.write(contentsOf: Data(bytes))
                    chunkBytes += UInt64(bytes.count)
                }
                guard chunkBytes > 0 else { throw MegaError.badResponse }
                offset += chunkBytes
                progress?(Double(offset) / Double(size))
                retries = 0
            } catch let e as MegaError {
                throw e
            } catch {
                retries += 1
                if retries > 3 { throw error }
                try await Task.sleep(nanoseconds: 1_000_000_000 * UInt64(retries))
            }
        }
        // Potong tepat ke ukuran: kelebihan byte dari server yang
        // tidak patuh Range tidak boleh bertahan di berkas akhir.
        try? handle.truncate(atOffset: size)
        return dest
    }

    // MARK: - cs API

    private static func cs(body: [[String: Any]], rootHandle: String? = nil) async throws -> [Any] {
        var comps = URLComponents(string: apiOrigin + "cs")!
        var items = [URLQueryItem(name: "id", value: String(Int.random(in: 1...999_999_999)))]
        if let rootHandle { items.append(URLQueryItem(name: "n", value: rootHandle)) }
        comps.queryItems = items
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw MegaError.http((resp as? HTTPURLResponse)?.statusCode ?? 0)
        }
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] else { throw MegaError.badResponse }
        return arr
    }
}
