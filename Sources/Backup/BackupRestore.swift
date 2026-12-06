import Foundation
import Compression
import CryptoKit

// MARK: - Backup & restore engine (v1.1.22)
//
// One .tgz file carries everything needed to move to a fresh install
// (the full-rename app, new bundle id): the Documents JSON state files,
// the Downloads folder (optional), and a passphrase-encrypted vault
// holding the Keychain-only values (login passwords, debrid keys, the
// LAN pairing token, API Tester secrets). The Keychain itself cannot
// move between bundle ids, so the vault is the bridge — and it is
// NEVER written unencrypted.
//
// Format (all inside the tar):
//   manifest.json  — format version, app version, what is included
//   mdm-*.json     — the state files, verbatim (only those that exist)
//   vault.json     — only when secrets exist; AES-GCM, key from the
//                    passphrase via PBKDF2-HMAC-SHA256 (100k rounds)
//   Downloads/...  — downloaded files, only when the user includes them
//
// Tar is written by hand (ustar + GNU longname) and gzip is framed by
// hand around the Compression framework's zlib stream — the app has no
// gzip library, and ZIPFoundation cannot produce tar.gz. Everything
// streams in 64 KiB chunks, so a multi-gigabyte Downloads folder does
// not need multi-gigabyte memory. Restore extracts to a staging dir
// first and only applies after the manifest + vault check out, so a
// corrupt archive never half-applies. The finished .tgz is then sealed
// whole (BackupEnvelope, chunked AES-GCM, same passphrase) — without
// it the file is opaque, not just the vault.

enum BackupError: Error, LocalizedError {
    case noDataToBackUp
    case corruptArchive(String)
    case unsupportedVersion(Int)
    case passphraseRequired
    case wrongPassphrase
    case fileTooLarge(String)
    case ioError(String)

    var errorDescription: String? {
        switch self {
        case .noDataToBackUp:
            return "Tidak ada data untuk di-backup."
        case .corruptArchive(let why):
            return "File backup rusak atau bukan backup MDM: \(why)"
        case .unsupportedVersion(let v):
            return "Format backup versi \(v) tidak didukung app ini."
        case .passphraseRequired:
            return "Backup ini terenkripsi — masukkan passphrase untuk membukanya."
        case .wrongPassphrase:
            return "Passphrase salah — vault tidak bisa dibuka."
        case .fileTooLarge(let name):
            return "Berkas terlalu besar untuk format tar: \(name)"
        case .ioError(let why):
            return why
        }
    }
}

// MARK: - Manifest + vault models

struct BackupManifest: Codable {
    var formatVersion: Int
    var appVersion: String
    var createdAt: Date
    var includesFiles: Bool
    var hasVault: Bool
    var files: [String]
}

struct BackupVault: Codable {
    var version: Int
    var kdf: String
    var iterations: Int
    var salt: String
    var blob: String
}

struct VaultLogin: Codable {
    var id: String
    var value: String
}

struct VaultApiSecret: Codable {
    var requestID: String
    var secrets: ApiAuthSecrets
}

struct VaultPayload: Codable {
    var passwords: [VaultLogin]
    var debrid: [String: String]
    var remoteToken: String?
    var apiSecrets: [VaultApiSecret]
}

// MARK: - Checksums (CRC-32 IEEE for gzip, Adler-32 for the zlib wrap)

enum Checksums {
    static let crcTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) == 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
            table[i] = c
        }
        return table
    }()

    static func crc32(_ bytes: UnsafeRawBufferPointer, crc: inout UInt32) {
        for byte in bytes {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
    }

    static func adler32(_ bytes: UnsafeRawBufferPointer, a: inout UInt32, b: inout UInt32) {
        for byte in bytes {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
    }
}

// MARK: - Gzip via the Compression framework (streaming)
//
// COMPRESSION_ZLIB produces/consumes a zlib stream: 2-byte header +
// raw deflate + 4-byte Adler-32. Gzip is that same deflate stream with
// a 10-byte header and a CRC-32 + size trailer instead, so the encode
// path strips the zlib header/trailer and the decode path re-adds them.

enum GzipIO {
    static let chunkSize = 64 * 1024

    private static let gzipHeader: [UInt8] = [0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03]

    static func compress(input: URL, output: URL) throws {
        let inHandle = try FileHandle(forReadingFrom: input)
        defer { try? inHandle.close() }
        // createFile does NOT truncate an existing file — remove first
        // so a stale tail can never survive a shorter rewrite.
        try? FileManager.default.removeItem(at: output)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        guard let outHandle = try? FileHandle(forWritingTo: output) else {
            throw BackupError.ioError("Tidak bisa menulis \(output.lastPathComponent)")
        }
        defer { try? outHandle.close() }
        try outHandle.write(Data(gzipHeader))

        // Xcode 26.3: dst_ptr/src_ptr are non-optional — nil is rejected
        // even with size 0; a dummy byte stands in (init overwrites them).
        var dummyByte: UInt8 = 0
        var stream = compression_stream(dst_ptr: &dummyByte, dst_size: 0, src_ptr: &dummyByte, src_size: 0, state: nil)
        // Pointer non-nil untuk src_ptr saat tidak ada data (src_size 0,
        // tidak pernah di-dereference) — `nil` ditolak Swift 6 di Xcode 26.3.
        let dummyPtr = UnsafePointer(&dummyByte)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw BackupError.ioError("Gagal memulai kompresi")
        }
        defer { compression_stream_destroy(&stream) }

        let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { outBuffer.deallocate() }

        var crc: UInt32 = 0xFFFF_FFFF
        var totalIn: UInt64 = 0
        // The zlib stream's first 2 output bytes are its header and its
        // last 4 are the Adler-32 — neither belongs in gzip. Hold back
        // the last 4 bytes seen so far; the first chunk also drops 2.
        var holdback = Data()
        var droppedHeader = false

        func drain(final: Bool) throws {
            var stuck = 0
            while true {
                stream.dst_ptr = outBuffer
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, final ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    stuck = 0
                    var chunk = Data(bytes: outBuffer, count: produced)
                    if !droppedHeader {
                        droppedHeader = true
                        chunk.removeFirst(min(2, chunk.count))
                    }
                    if !chunk.isEmpty {
                        let combined = holdback + chunk
                        if combined.count > 4 {
                            try outHandle.write(combined.prefix(combined.count - 4))
                            holdback = Data(combined.suffix(4))
                        } else {
                            holdback = combined
                        }
                    }
                }
                if status == COMPRESSION_STATUS_END { break }
                if status == COMPRESSION_STATUS_ERROR {
                    throw BackupError.ioError("Kompresi gagal")
                }
                if !final {
                    if stream.src_size == 0 && produced == 0 { break }
                } else if produced == 0 && stream.src_size == 0 {
                    // Finalize must eventually return END; if it spins
                    // with no progress, the stream is broken, not slow.
                    stuck += 1
                    if stuck > 100 { throw BackupError.ioError("Kompresi tidak selesai") }
                }
            }
        }

        while true {
            guard let data = try inHandle.read(upToCount: chunkSize), !data.isEmpty else { break }
            totalIn += UInt64(data.count)
            data.withUnsafeBytes { raw in
                var crcCopy = crc
                Checksums.crc32(raw, crc: &crcCopy)
                crc = crcCopy
            }
            try data.withUnsafeBytes { raw in
                stream.src_ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) ?? dummyPtr
                stream.src_size = raw.count
                try drain(final: false)
            }
        }
        stream.src_ptr = dummyPtr
        stream.src_size = 0
        try drain(final: true)
        // holdback now holds exactly the Adler-32 — discard it.

        var trailer = Data(count: 8)
        let finalCRC = crc ^ 0xFFFF_FFFF
        let finalSize = UInt32(truncatingIfNeeded: totalIn)
        trailer.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: finalCRC.littleEndian, as: UInt32.self)
            raw.storeBytes(of: finalSize.littleEndian, toByteOffset: 4, as: UInt32.self)
        }
        try outHandle.write(trailer)
    }

    static func decompress(input: URL, output: URL) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: input.path)
        guard let fileSize = attrs[.size] as? NSNumber, fileSize.int64Value >= 18 else {
            throw BackupError.corruptArchive("berkas terlalu kecil")
        }
        let totalSize = fileSize.uint64Value
        let inHandle = try FileHandle(forReadingFrom: input)
        defer { try? inHandle.close() }
        try? FileManager.default.removeItem(at: output)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        guard let outHandle = try? FileHandle(forWritingTo: output) else {
            throw BackupError.ioError("Tidak bisa menulis \(output.lastPathComponent)")
        }
        defer { try? outHandle.close() }

        // Parse the gzip header (ours is always 10 bytes, flags 0 — but
        // accept the general form so a foreign gzip still reads).
        guard let head = try inHandle.read(upToCount: 10), head.count == 10,
              head[0] == 0x1F, head[1] == 0x8B, head[2] == 0x08 else {
            throw BackupError.corruptArchive("bukan berkas gzip")
        }
        let flags = head[3]
        var headerSize: UInt64 = 10
        if flags & 0x04 != 0 {
            guard let lenData = try inHandle.read(upToCount: 2), lenData.count == 2 else {
                throw BackupError.corruptArchive("header XLEN rusak")
            }
            let xlen = UInt64(lenData[0]) | (UInt64(lenData[1]) << 8)
            try inHandle.seek(toOffset: headerSize + 2 + xlen)
            headerSize += 2 + xlen
        }
        if flags & 0x08 != 0 { headerSize += try skipZeroTerminated(handle: inHandle, from: headerSize) }
        if flags & 0x10 != 0 { headerSize += try skipZeroTerminated(handle: inHandle, from: headerSize) }
        if flags & 0x02 != 0 { headerSize += 2 }
        try inHandle.seek(toOffset: headerSize)
        // The deflate payload is everything up to the 8-byte trailer.
        let payloadEnd = totalSize - 8
        guard payloadEnd >= headerSize else {
            throw BackupError.corruptArchive("payload gzip kosong")
        }
        // Stored trailer: CRC-32 + ISIZE, for the integrity check.
        let trailerHandle = try FileHandle(forReadingFrom: input)
        defer { try? trailerHandle.close() }
        try trailerHandle.seek(toOffset: totalSize - 8)
        guard let trailer = try trailerHandle.read(upToCount: 8), trailer.count == 8 else {
            throw BackupError.corruptArchive("trailer gzip hilang")
        }
        let storedCRC = trailer.withUnsafeBytes { $0.load(as: UInt32.self) }.littleEndian
        let storedSize = trailer.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) }.littleEndian

        // Xcode 26.3: dst_ptr/src_ptr are non-optional — nil is rejected
        // even with size 0; a dummy byte stands in (init overwrites them).
        var dummyByte: UInt8 = 0
        var stream = compression_stream(dst_ptr: &dummyByte, dst_size: 0, src_ptr: &dummyByte, src_size: 0, state: nil)
        // Pointer non-nil untuk src_ptr saat tidak ada data (src_size 0,
        // tidak pernah di-dereference) — `nil` ditolak Swift 6 di Xcode 26.3.
        let dummyPtr = UnsafePointer(&dummyByte)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw BackupError.ioError("Gagal memulai dekompresi")
        }
        defer { compression_stream_destroy(&stream) }

        let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { outBuffer.deallocate() }
        let inBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { inBuffer.deallocate() }

        var crc: UInt32 = 0xFFFF_FFFF
        var adlerA: UInt32 = 1
        var adlerB: UInt32 = 0
        var totalOut: UInt64 = 0

        func feed(_ data: Data, final: Bool) throws {
            var stuck = 0
            try data.withUnsafeBytes { raw in
                stream.src_ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) ?? dummyPtr
                stream.src_size = raw.count
                while true {
                    stream.dst_ptr = outBuffer
                    stream.dst_size = chunkSize
                    let status = compression_stream_process(&stream, final ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    let produced = chunkSize - stream.dst_size
                    if produced > 0 {
                        stuck = 0
                        let outData = Data(bytes: outBuffer, count: produced)
                        totalOut += UInt64(produced)
                        outData.withUnsafeBytes { rawOut in
                            var crcCopy = crc
                            Checksums.crc32(rawOut, crc: &crcCopy)
                            crc = crcCopy
                            Checksums.adler32(rawOut, a: &adlerA, b: &adlerB)
                        }
                        try outHandle.write(outData)
                    }
                    if status == COMPRESSION_STATUS_END { return }
                    if status == COMPRESSION_STATUS_ERROR {
                        throw BackupError.corruptArchive("aliran deflate rusak")
                    }
                    if !final {
                        if stream.src_size == 0 && produced == 0 { return }
                    } else if produced == 0 && stream.src_size == 0 {
                        // The decoder still wants input that will never
                        // come — the stream is truncated, not slow.
                        stuck += 1
                        if stuck > 100 { throw BackupError.corruptArchive("aliran deflate terpotong") }
                    }
                }
            }
        }

        // The zlib decoder wants its 2-byte header first; the payload
        // that follows is the raw deflate stream from the gzip file.
        try feed(Data([0x78, 0x9C]), final: false)
        var remaining = payloadEnd - headerSize
        try inHandle.seek(toOffset: headerSize)
        while remaining > 0 {
            let want = Int(min(UInt64(chunkSize), remaining))
            guard let data = try inHandle.read(upToCount: want), !data.isEmpty else { break }
            remaining -= UInt64(data.count)
            try feed(data, final: false)
        }
        // Feed the Adler-32 the decoder expects (computed over what we
        // actually decoded), then finalize.
        var adlerBytes = Data(count: 4)
        let adler = (adlerB << 16) | adlerA
        adlerBytes.withUnsafeMutableBytes { $0.storeBytes(of: adler.bigEndian, as: UInt32.self) }
        stream.src_ptr = dummyPtr
        stream.src_size = 0
        try feed(adlerBytes, final: true)

        let finalCRC = crc ^ 0xFFFF_FFFF
        guard finalCRC == storedCRC else {
            throw BackupError.corruptArchive("CRC-32 tidak cocok — isi berubah/rusak")
        }
        guard UInt32(truncatingIfNeeded: totalOut) == storedSize else {
            throw BackupError.corruptArchive("ukuran hasil tidak cocok")
        }
    }

    private static func skipZeroTerminated(handle: FileHandle, from offset: UInt64) throws -> UInt64 {
        var skipped: UInt64 = 0
        try handle.seek(toOffset: offset)
        while true {
            guard let byte = try handle.read(upToCount: 1), !byte.isEmpty else { break }
            skipped += 1
            if byte[0] == 0 { break }
        }
        return skipped
    }
}

// MARK: - Tar (ustar, streaming)

enum TarIO {
    enum Entry {
        case data(name: String, data: Data)
        case file(name: String, url: URL)
    }

    private static let blockSize = 512

    static func write(to tarURL: URL, entries: [Entry]) throws {
        try? FileManager.default.removeItem(at: tarURL)
        FileManager.default.createFile(atPath: tarURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: tarURL) else {
            throw BackupError.ioError("Tidak bisa menulis \(tarURL.lastPathComponent)")
        }
        defer { try? handle.close() }
        for entry in entries {
            switch entry {
            case .data(let name, let data):
                try writeHeader(handle: handle, name: name, size: UInt64(data.count), mtime: Date().timeIntervalSince1970)
                try writeData(handle: handle, data: data)
            case .file(let name, let url):
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                guard let size = attrs[.size] as? NSNumber else { continue }
                guard size.uint64Value <= 0o77777777777 else {
                    throw BackupError.fileTooLarge(name)
                }
                let mtime = (attrs[.modificationDate] as? Date ?? Date()).timeIntervalSince1970
                try writeHeader(handle: handle, name: name, size: size.uint64Value, mtime: mtime)
                guard let inHandle = try? FileHandle(forReadingFrom: url) else { continue }
                defer { try? inHandle.close() }
                var remaining = size.uint64Value
                while remaining > 0 {
                    let want = Int(min(UInt64(GzipIO.chunkSize), remaining))
                    guard let chunk = try inHandle.read(upToCount: want), !chunk.isEmpty else { break }
                    remaining -= UInt64(chunk.count)
                    try handle.write(chunk)
                }
                let pad = (blockSize - Int(size.uint64Value % UInt64(blockSize))) % blockSize
                if pad > 0 { try handle.write(Data(count: pad)) }
            }
        }
        try handle.write(Data(count: blockSize * 2))
    }

    private static func writeHeader(handle: FileHandle, name: String, size: UInt64, mtime: TimeInterval) throws {
        let nameBytes = [UInt8](name.utf8)
        if nameBytes.count > 100 {
            // GNU longname: a 'L' entry carries the full name first.
            var longData = Data(nameBytes)
            longData.append(0)
            try writeHeader(handle: handle, name: "././@LongLink", size: UInt64(longData.count), mtime: mtime, typeflag: UInt8(ascii: "L"))
            try writeData(handle: handle, data: longData)
        }
        try writeHeader(handle: handle, name: name, size: size, mtime: mtime, typeflag: UInt8(ascii: "0"), truncatedName: true)
    }

    private static func writeHeader(handle: FileHandle, name: String, size: UInt64, mtime: TimeInterval, typeflag: UInt8, truncatedName: Bool = false) throws {
        var header = [UInt8](repeating: 0, count: blockSize)
        func put(_ bytes: [UInt8], at offset: Int, length: Int) {
            let count = min(bytes.count, length)
            header.replaceSubrange(offset..<(offset + count), with: bytes[0..<count])
        }
        func putString(_ s: String, at offset: Int, length: Int) {
            put([UInt8](s.utf8), at: offset, length: length)
        }
        func putOctal(_ value: UInt64, at offset: Int, length: Int) {
            let text = String(value, radix: 8)
            let padded = String(repeating: "0", count: max(0, length - 1 - text.count)) + text
            put([UInt8](padded.utf8), at: offset, length: length - 1)
        }
        let nameBytes = [UInt8](name.utf8)
        put(truncatedName ? Array(nameBytes.prefix(100)) : nameBytes, at: 0, length: 100)
        putString("0000644", at: 100, length: 8)
        putString("0000000", at: 108, length: 8)
        putString("0000000", at: 116, length: 8)
        putOctal(size, at: 124, length: 12)
        putOctal(UInt64(mtime), at: 136, length: 12)
        // Checksum field is spaces while summing.
        for i in 148..<156 { header[i] = 0x20 }
        header[156] = typeflag
        putString("ustar", at: 257, length: 6)
        putString("00", at: 263, length: 2)
        let sum = header.reduce(0) { $0 + Int($1) }
        let sumText = String(format: "%06o", sum)
        put([UInt8](sumText.utf8), at: 148, length: 6)
        header[154] = 0
        header[155] = 0x20
        try handle.write(Data(header))
    }

    private static func writeData(handle: FileHandle, data: Data) throws {
        try handle.write(data)
        let pad = (blockSize - (data.count % blockSize)) % blockSize
        if pad > 0 { try handle.write(Data(count: pad)) }
    }

    /// Extracts a tar into destDir. Returns the extracted relative paths
    /// (files only). Names that would escape destDir are rejected.
    static func extract(from tarURL: URL, to destDir: URL) throws -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: tarURL) else {
            throw BackupError.ioError("Tidak bisa membaca \(tarURL.lastPathComponent)")
        }
        defer { try? handle.close() }
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        var extracted: [String] = []
        var pendingLongName: String?
        var emptyBlocks = 0
        while true {
            guard let header = try handle.read(upToCount: blockSize), header.count == blockSize else {
                throw BackupError.corruptArchive("tar terpotong")
            }
            if header.allSatisfy({ $0 == 0 }) {
                emptyBlocks += 1
                if emptyBlocks >= 2 { break }
                continue
            }
            emptyBlocks = 0
            let storedSum = parseOctal(header, offset: 148, length: 8)
            var computed = 0
            for i in 0..<blockSize { computed += (i >= 148 && i < 156) ? 0x20 : Int(header[i]) }
            guard storedSum == computed else {
                throw BackupError.corruptArchive("checksum header tar tidak cocok")
            }
            let typeflag = header[156]
            let size = parseOctal(header, offset: 124, length: 12)
            let name = parseName(header, longName: pendingLongName)
            pendingLongName = nil
            if typeflag == UInt8(ascii: "L") {
                let nameData = try readExact(handle: handle, count: Int(size))
                skipPadding(handle: handle, size: UInt64(size))
                pendingLongName = String(bytes: nameData.prefix(while: { $0 != 0 }), encoding: .utf8)
                continue
            }
            guard !name.isEmpty else {
                skipPadding(handle: handle, size: UInt64(size))
                continue
            }
            guard isSafeRelativePath(name) else {
                throw BackupError.corruptArchive("nama berkas tidak aman: \(name)")
            }
            let dest = destDir.appendingPathComponent(name)
            if typeflag == UInt8(ascii: "5") {
                try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
                continue
            }
            guard typeflag == UInt8(ascii: "0") || typeflag == 0 else {
                skipPadding(handle: handle, size: UInt64(size))
                continue
            }
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: dest)
            FileManager.default.createFile(atPath: dest.path, contents: nil)
            guard let outHandle = try? FileHandle(forWritingTo: dest) else {
                throw BackupError.ioError("Tidak bisa menulis \(name)")
            }
            var remaining = size
            while remaining > 0 {
                let want = Int(min(UInt64(GzipIO.chunkSize), UInt64(remaining)))
                guard let chunk = try handle.read(upToCount: want), !chunk.isEmpty else {
                    try? outHandle.close()
                    throw BackupError.corruptArchive("tar terpotong di \(name)")
                }
                remaining -= chunk.count
                try outHandle.write(chunk)
            }
            try? outHandle.close()
            skipPadding(handle: handle, size: UInt64(size))
            extracted.append(name)
        }
        return extracted
    }

    private static func parseOctal(_ header: Data, offset: Int, length: Int) -> Int {
        let slice = header[offset..<(offset + length)]
        let text = String(bytes: slice, encoding: .ascii)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
            ?? ""
        return Int(text, radix: 8) ?? 0
    }

    private static func parseName(_ header: Data, longName: String?) -> String {
        if let long = longName, !long.isEmpty { return long }
        let slice = header[0..<100]
        let bytes = slice.prefix(while: { $0 != 0 })
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }

    private static func isSafeRelativePath(_ name: String) -> Bool {
        if name.hasPrefix("/") || name.hasPrefix("~") { return false }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.contains("..")
    }

    private static func readExact(handle: FileHandle, count: Int) throws -> Data {
        var result = Data()
        var remaining = count
        while remaining > 0 {
            guard let chunk = try handle.read(upToCount: remaining), !chunk.isEmpty else { break }
            result.append(chunk)
            remaining -= chunk.count
        }
        return result
    }

    private static func skipPadding(handle: FileHandle, size: UInt64) {
        let pad = (blockSize - Int(size % UInt64(blockSize))) % blockSize
        guard pad > 0, let current = try? handle.offset() else { return }
        try? handle.seek(toFileOffset: current + UInt64(pad))
    }
}

// MARK: - Vault crypto (PBKDF2-HMAC-SHA256 + AES-GCM, CryptoKit only)

enum BackupCrypto {
    static let iterations = 100_000
    static let saltLength = 16
    static let keyLength = 32

    static func seal(_ payload: VaultPayload, passphrase: String) throws -> BackupVault {
        let salt = Data((0..<saltLength).map { _ in UInt8.random(in: .min ... .max) })
        let key = SymmetricKey(data: pbkdf2(password: Data(passphrase.utf8), salt: salt, iterations: iterations, keyLength: keyLength))
        let plain = try JSONEncoder().encode(payload)
        let sealed = try AES.GCM.seal(plain, using: key)
        guard let combined = sealed.combined else {
            throw BackupError.ioError("Gagal mengenkripsi vault")
        }
        return BackupVault(version: 1, kdf: "pbkdf2-sha256", iterations: iterations,
                           salt: salt.base64EncodedString(), blob: combined.base64EncodedString())
    }

    static func open(_ vault: BackupVault, passphrase: String) throws -> VaultPayload {
        guard vault.version == 1,
              let salt = Data(base64Encoded: vault.salt),
              let combined = Data(base64Encoded: vault.blob) else {
            throw BackupError.corruptArchive("vault rusak")
        }
        let key = SymmetricKey(data: pbkdf2(password: Data(passphrase.utf8), salt: salt,
                                            iterations: vault.iterations, keyLength: keyLength))
        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.SealedBox(combined: combined)
        } catch {
            throw BackupError.corruptArchive("vault rusak")
        }
        let plain: Data
        do {
            plain = try AES.GCM.open(sealedBox, using: key)
        } catch {
            throw BackupError.wrongPassphrase
        }
        do {
            return try JSONDecoder().decode(VaultPayload.self, from: plain)
        } catch {
            throw BackupError.corruptArchive("isi vault tidak bisa dibaca")
        }
    }

    /// PBKDF2 with HMAC-SHA256 as the PRF. CryptoKit has HMAC but no
    /// PBKDF2, so the iteration is written out (RFC 2898 §5.2).
    static func pbkdf2(password: Data, salt: Data, iterations: Int, keyLength: Int) -> Data {
        let prfKey = SymmetricKey(data: password)
        var derived = Data()
        var blockIndex: UInt32 = 1
        while derived.count < keyLength {
            var block = Data(salt)
            var be = blockIndex.bigEndian
            block.append(Data(bytes: &be, count: 4))
            var u = Data(HMAC<SHA256>.authenticationCode(for: block, using: prfKey))
            var t = u
            if iterations > 1 {
                for _ in 1..<iterations {
                    u = Data(HMAC<SHA256>.authenticationCode(for: u, using: prfKey))
                    for i in 0..<t.count { t[i] ^= u[i] }
                }
            }
            derived.append(t)
            blockIndex += 1
        }
        return derived.prefix(keyLength)
    }
}

// MARK: - Outer envelope: the whole backup file is encrypted
//
// The vault protects the Keychain secrets, but the tar itself holds
// everything else in the clear (history, chats, download list) —
// anyone holding the .tgz could read all of it. So the finished .tgz
// is sealed as well, in 1 MiB chunks (AES-GCM per chunk, same
// passphrase as the vault, PBKDF2 key) so a multi-gigabyte backup
// never needs multi-gigabyte memory. File layout:
//   "MDM1" + salt(16) + [u32be sealedLen + sealedBox(combined)]*
// A file without the magic is a legacy plain .tgz and still restores.

enum BackupEnvelope {
    static let magic: [UInt8] = [0x4D, 0x44, 0x4D, 0x31] // "MDM1"
    static let chunkPlainSize = 1024 * 1024

    static func isEncrypted(url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let head = try? handle.read(upToCount: 4) else { return false }
        try? handle.close()
        return head.count == 4 && [UInt8](head) == magic
    }

    static func seal(input: URL, output: URL, passphrase: String) throws {
        let salt = Data((0..<BackupCrypto.saltLength).map { _ in UInt8.random(in: .min ... .max) })
        let key = SymmetricKey(data: BackupCrypto.pbkdf2(password: Data(passphrase.utf8), salt: salt, iterations: BackupCrypto.iterations, keyLength: BackupCrypto.keyLength))
        let inHandle = try FileHandle(forReadingFrom: input)
        defer { try? inHandle.close() }
        try? FileManager.default.removeItem(at: output)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        guard let outHandle = try? FileHandle(forWritingTo: output) else {
            throw BackupError.ioError("Tidak bisa menulis \(output.lastPathComponent)")
        }
        defer { try? outHandle.close() }
        try outHandle.write(Data(magic))
        try outHandle.write(salt)
        while true {
            guard let chunk = try inHandle.read(upToCount: chunkPlainSize), !chunk.isEmpty else { break }
            let sealed = try AES.GCM.seal(chunk, using: key)
            guard let combined = sealed.combined else {
                throw BackupError.ioError("Gagal mengenkripsi backup")
            }
            var len = UInt32(combined.count).bigEndian
            try outHandle.write(Data(bytes: &len, count: 4))
            try outHandle.write(combined)
        }
    }

    static func open(input: URL, output: URL, passphrase: String) throws {
        let inHandle = try FileHandle(forReadingFrom: input)
        defer { try? inHandle.close() }
        guard let head = try inHandle.read(upToCount: 4), [UInt8](head) == magic else {
            throw BackupError.corruptArchive("bukan backup terenkripsi")
        }
        guard let salt = try inHandle.read(upToCount: BackupCrypto.saltLength), salt.count == BackupCrypto.saltLength else {
            throw BackupError.corruptArchive("salt backup hilang")
        }
        let key = SymmetricKey(data: BackupCrypto.pbkdf2(password: Data(passphrase.utf8), salt: salt, iterations: BackupCrypto.iterations, keyLength: BackupCrypto.keyLength))
        try? FileManager.default.removeItem(at: output)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        guard let outHandle = try? FileHandle(forWritingTo: output) else {
            throw BackupError.ioError("Tidak bisa menulis \(output.lastPathComponent)")
        }
        defer { try? outHandle.close() }
        var chunkIndex = 0
        while true {
            guard let lenData = try inHandle.read(upToCount: 4), !lenData.isEmpty else { break }
            guard lenData.count == 4 else {
                throw BackupError.corruptArchive("backup terpotong")
            }
            let sealedLen = Int(UInt32(bigEndian: lenData.withUnsafeBytes { $0.load(as: UInt32.self) }))
            guard sealedLen > 0, sealedLen <= chunkPlainSize + 64 else {
                throw BackupError.corruptArchive("blok backup rusak")
            }
            guard let sealedData = try inHandle.read(upToCount: sealedLen), sealedData.count == sealedLen else {
                throw BackupError.corruptArchive("backup terpotong")
            }
            let plain: Data
            do {
                let box = try AES.GCM.SealedBox(combined: sealedData)
                plain = try AES.GCM.open(box, using: key)
            } catch {
                // A failure on the first chunk means the passphrase is
                // wrong; a later chunk already proved it right, so a
                // failure there is corruption, not a wrong passphrase.
                if chunkIndex == 0 { throw BackupError.wrongPassphrase }
                throw BackupError.corruptArchive("blok backup rusak")
            }
            try outHandle.write(plain)
            chunkIndex += 1
        }
    }
}

// MARK: - Summaries

struct BackupSummary {
    var fileName: String
    var totalBytes: Int64
    var jsonFileCount: Int
    var downloadsFileCount: Int
    var downloadsBytes: Int64
    var loginCount: Int
    var secretCount: Int
}

struct RestoreSummary {
    var jsonFilesRestored: Int
    var downloadsFilesRestored: Int
    var loginsRestored: Int
    var secretsRestored: Int
    var hadVault: Bool
}

// MARK: - Engine

enum BackupEngine {
    static let restoredNotification = Notification.Name("mdmBackupRestored")
    static let formatVersion = 1
    static let manifestName = "manifest.json"
    static let vaultName = "vault.json"
    static let downloadsPrefix = "Downloads/"

    /// The Documents JSON files a backup carries (only those that exist
    /// on disk are included). Segments in Caches/mdm-segments are NOT
    /// backed up — an interrupted download restarts from its .part file.
    static let jsonFiles = [
        "mdm-state.json",
        "mdm-browser-settings.json",
        "mdm-browser-history.json",
        "mdm-reading-list.json",
        "mdm-logins.json",
        "mdm-browser-tabs.json",
        "mdm-ai-chats.json",
        "mdm-api-requests.json",
    ]

    static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var downloadsURL: URL {
        documentsURL.appendingPathComponent("Downloads", isDirectory: true)
    }

    /// Downloads folder inventory (for the export sheet): file count +
    /// total bytes, ignoring in-progress .part files.
    static func downloadsInventory() -> (count: Int, bytes: Int64) {
        var count = 0
        var bytes: Int64 = 0
        guard let enumerator = FileManager.default.enumerator(at: downloadsURL, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else {
            return (0, 0)
        }
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  url.pathExtension.lowercased() != "part" else { continue }
            count += 1
            bytes += Int64(values.fileSize ?? 0)
        }
        return (count, bytes)
    }

    private static func collectVault(passwords: PasswordStore) -> VaultPayload {
        var payload = VaultPayload(passwords: [], debrid: [:], remoteToken: nil, apiSecrets: [])
        for login in passwords.logins {
            if let value = passwords.password(for: login), !value.isEmpty {
                payload.passwords.append(VaultLogin(id: login.id.uuidString, value: value))
            }
        }
        for service in DebridService.allCases {
            let key = MDMSecrets.debridKey(for: service)
            if !key.isEmpty { payload.debrid[service.rawValue] = key }
        }
        if let token = MDMSecrets.currentRemoteToken(), !token.isEmpty {
            payload.remoteToken = token
        }
        if let data = try? Data(contentsOf: documentsURL.appendingPathComponent("mdm-api-requests.json")),
           let requests = try? JSONDecoder().decode([ApiRequest].self, from: data) {
            for request in requests {
                let secrets = MDMSecrets.loadApiSecrets(for: request.id)
                if !secrets.isEmpty {
                    payload.apiSecrets.append(VaultApiSecret(requestID: request.id.uuidString, secrets: secrets))
                }
            }
        }
        return payload
    }

    private static func vaultIsEmpty(_ payload: VaultPayload) -> Bool {
        payload.passwords.isEmpty && payload.debrid.isEmpty && payload.remoteToken == nil && payload.apiSecrets.isEmpty
    }

    static func makeBackup(passwords: PasswordStore, includeFiles: Bool, passphrase: String) throws -> (url: URL, summary: BackupSummary) {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("mdm-backup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        // The whole backup is encrypted (see BackupEnvelope) — a
        // passphrase is mandatory for every backup, not just when
        // secrets exist.
        guard !passphrase.isEmpty else { throw BackupError.passphraseRequired }
        let payload = collectVault(passwords: passwords)
        let hasVault = !vaultIsEmpty(payload)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let fileName = "MJRBrowser-Backup-\(formatter.string(from: Date())).tgz"

        var includedJSON: [String] = []
        var entries: [TarIO.Entry] = []
        for name in jsonFiles {
            let url = documentsURL.appendingPathComponent(name)
            guard fm.fileExists(atPath: url.path) else { continue }
            includedJSON.append(name)
            entries.append(.file(name: name, url: url))
        }
        if hasVault {
            let vault = try BackupCrypto.seal(payload, passphrase: passphrase)
            let vaultData = try JSONEncoder().encode(vault)
            entries.append(.data(name: vaultName, data: vaultData))
        }
        var downloadsCount = 0
        var downloadsBytes: Int64 = 0
        if includeFiles,
           let enumerator = fm.enumerator(at: downloadsURL, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true,
                      url.pathExtension.lowercased() != "part" else { continue }
                let relative = url.path.replacingOccurrences(of: downloadsURL.path + "/", with: "")
                entries.append(.file(name: downloadsPrefix + relative, url: url))
                downloadsCount += 1
                downloadsBytes += Int64(values.fileSize ?? 0)
            }
        }
        guard !entries.isEmpty else { throw BackupError.noDataToBackUp }
        let manifest = BackupManifest(formatVersion: formatVersion,
                                      appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                                      createdAt: Date(), includesFiles: includeFiles,
                                      hasVault: hasVault, files: includedJSON)
        let manifestData = try JSONEncoder().encode(manifest)
        entries.insert(.data(name: manifestName, data: manifestData), at: 0)

        let tarURL = workDir.appendingPathComponent("backup.tar")
        try TarIO.write(to: tarURL, entries: entries)
        let gzURL = workDir.appendingPathComponent("backup.tgz")
        try GzipIO.compress(input: tarURL, output: gzURL)
        // The finished file keeps the .tgz name, but its bytes are the
        // encrypted envelope — without the passphrase it is opaque.
        let tgzURL = workDir.appendingPathComponent(fileName)
        try BackupEnvelope.seal(input: gzURL, output: tgzURL, passphrase: passphrase)
        // Keep the .tgz outside the work dir so the defer cleanup does
        // not delete it before the share sheet reads it.
        let finalURL = fm.temporaryDirectory.appendingPathComponent(fileName)
        try? fm.removeItem(at: finalURL)
        try fm.moveItem(at: tgzURL, to: finalURL)
        let totalBytes = (try? fm.attributesOfItem(atPath: finalURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let summary = BackupSummary(fileName: fileName, totalBytes: totalBytes,
                                    jsonFileCount: includedJSON.count,
                                    downloadsFileCount: downloadsCount, downloadsBytes: downloadsBytes,
                                    loginCount: payload.passwords.count,
                                    secretCount: payload.debrid.count + payload.apiSecrets.count + (payload.remoteToken == nil ? 0 : 1))
        return (finalURL, summary)
    }

    static func restore(from tgzURL: URL, passphrase: String?, passwords: PasswordStore) throws -> RestoreSummary {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("mdm-restore-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let inputURL = workDir.appendingPathComponent("input.tgz")
        try fm.copyItem(at: tgzURL, to: inputURL)
        // Encrypted backups (magic "MDM1") open with the passphrase
        // first; a file without the magic is a legacy plain .tgz and
        // still restores as before.
        let plainTGZ: URL
        if BackupEnvelope.isEncrypted(url: inputURL) {
            guard let passphrase, !passphrase.isEmpty else { throw BackupError.passphraseRequired }
            let decryptedURL = workDir.appendingPathComponent("decrypted.tgz")
            try BackupEnvelope.open(input: inputURL, output: decryptedURL, passphrase: passphrase)
            plainTGZ = decryptedURL
        } else {
            plainTGZ = inputURL
        }
        let tarURL = workDir.appendingPathComponent("backup.tar")
        try GzipIO.decompress(input: plainTGZ, output: tarURL)
        let extractedDir = workDir.appendingPathComponent("extracted", isDirectory: true)
        let extracted = try TarIO.extract(from: tarURL, to: extractedDir)

        guard let manifestData = try? Data(contentsOf: extractedDir.appendingPathComponent(manifestName)),
              let manifest = try? JSONDecoder().decode(BackupManifest.self, from: manifestData) else {
            throw BackupError.corruptArchive("manifest.json hilang/rusak")
        }
        guard manifest.formatVersion == formatVersion else {
            throw BackupError.unsupportedVersion(manifest.formatVersion)
        }

        var payload: VaultPayload?
        if manifest.hasVault {
            guard let vaultData = try? Data(contentsOf: extractedDir.appendingPathComponent(vaultName)),
                  let vault = try? JSONDecoder().decode(BackupVault.self, from: vaultData) else {
                throw BackupError.corruptArchive("vault.json hilang/rusak")
            }
            guard let passphrase, !passphrase.isEmpty else { throw BackupError.passphraseRequired }
            payload = try BackupCrypto.open(vault, passphrase: passphrase)
        }

        var jsonRestored = 0
        for name in manifest.files {
            let src = extractedDir.appendingPathComponent(name)
            guard fm.fileExists(atPath: src.path),
                  let data = try? Data(contentsOf: src) else { continue }
            try data.write(to: documentsURL.appendingPathComponent(name), options: .atomic)
            jsonRestored += 1
        }
        var downloadsRestored = 0
        for name in extracted where name.hasPrefix(downloadsPrefix) {
            let src = extractedDir.appendingPathComponent(name)
            let relative = String(name.dropFirst(downloadsPrefix.count))
            let dest = downloadsURL.appendingPathComponent(relative)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
            do {
                try fm.copyItem(at: src, to: dest)
                downloadsRestored += 1
            } catch {
                continue
            }
        }

        var loginsRestored = 0
        var secretsRestored = 0
        if let payload {
            for entry in payload.passwords {
                guard let id = UUID(uuidString: entry.id) else { continue }
                passwords.importPassword(id: id, value: entry.value)
                loginsRestored += 1
            }
            for (raw, key) in payload.debrid {
                guard let service = DebridService(rawValue: raw) else { continue }
                MDMSecrets.saveDebridKey(key, for: service)
                secretsRestored += 1
            }
            if let token = payload.remoteToken, !token.isEmpty {
                MDMSecrets.restoreRemoteToken(token)
                secretsRestored += 1
            }
            for entry in payload.apiSecrets {
                guard let id = UUID(uuidString: entry.requestID) else { continue }
                MDMSecrets.saveApiSecrets(entry.secrets, for: id)
                secretsRestored += 1
            }
        }

        NotificationCenter.default.post(name: restoredNotification, object: nil)
        return RestoreSummary(jsonFilesRestored: jsonRestored, downloadsFilesRestored: downloadsRestored,
                              loginsRestored: loginsRestored, secretsRestored: secretsRestored,
                              hadVault: manifest.hasVault)
    }
}
