import Foundation

// Multi-connection segmented downloader — port native dari algoritma inti
// DownloadEngine iOS (probe 1 byte -> pecah segmen -> unduh paralel per
// Range -> gabung), TANPA bagian iOS-only (background session,
// AppSettings, LiveActivity, DownloadStore). Dipakai intake native untuk
// unduhan file, untuk segmen HLS (daftar URL bagian), dan untuk bagian
// video/audio YouTube (downloadFile — probe sudah dilakukan pemanggil).
struct NativeSegmentedDownloader {
    struct Probe {
        var total: Int64?
        var acceptRanges: Bool
        var fileName: String?
        var mimeType: String?
        var finalURL: URL
    }

    struct Segment: Codable {
        var start: Int64
        var end: Int64 // inklusif
        var file: String
        var received: Int64
        var done: Bool
    }

    static let connections = 8
    static let minSegmentBytes: Int64 = 1024 * 1024

    static var segmentsDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("mjr-segments", isDirectory: true)
    }

    // MARK: - Probe (1 byte, seperti DownloadEngine.probe)

    static func probe(url: URL, referrer: String?, cookies: String?, post: String?, postType: String?) async throws -> Probe {
        var request = URLRequest(url: url)
        request.httpMethod = post == nil ? "GET" : "POST"
        if let post {
            request.httpBody = post.data(using: .utf8)
            if let postType { request.setValue(postType, forHTTPHeaderField: "Content-Type") }
        }
        if let cookies, !cookies.isEmpty { request.setValue(cookies, forHTTPHeaderField: "Cookie") }
        if let referrer, !referrer.isEmpty { request.setValue(referrer, forHTTPHeaderField: "Referer") }
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "MJRSegment", code: code, userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(code)"])
        }
        var total: Int64?
        if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = contentRange.lastIndex(of: "/") {
            total = Int64(contentRange[contentRange.index(after: slash)...])
        }
        if total == nil, let length = http.value(forHTTPHeaderField: "Content-Length"), http.statusCode == 200 {
            total = Int64(length)
        }
        let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased().contains("bytes") || http.statusCode == 206
        var fileName: String?
        if let disposition = http.value(forHTTPHeaderField: "Content-Disposition") {
            fileName = fileNameFromContentDisposition(disposition)
        }
        // Badan probe 1 byte tidak dipakai; hanya header yang dibaca.
        _ = data
        return Probe(total: total, acceptRanges: acceptRanges, fileName: fileName, mimeType: http.mimeType, finalURL: http.url ?? url)
    }

    static func fileNameFromContentDisposition(_ disposition: String) -> String? {
        if let range = disposition.range(of: "filename*=") {
            let rest = String(disposition[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            let parts = rest.components(separatedBy: "''")
            let raw = parts.count == 2 ? parts[1] : rest
            let clean = raw.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if let clean, !clean.isEmpty { return clean.removingPercentEncoding ?? clean }
        }
        if let range = disposition.range(of: "filename=") {
            let rest = String(disposition[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            let clean = rest.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if let clean, !clean.isEmpty { return clean.removingPercentEncoding ?? clean }
        }
        return nil
    }

    // MARK: - Segmen

    static func buildSegments(total: Int64, connections: Int, prefix: String) -> [Segment] {
        let count = max(1, min(connections, Int(total / minSegmentBytes) + 1))
        let size = total / Int64(count)
        var segments: [Segment] = []
        for index in 0..<count {
            let start = Int64(index) * size
            let end = index == count - 1 ? total - 1 : (Int64(index + 1) * size) - 1
            segments.append(Segment(start: start, end: end, file: "\(prefix)-\(index).seg", received: 0, done: false))
        }
        return segments
    }

    // Satu file dari probe yang sudah dilakukan pemanggil: segmen paralel
    // kalau server mendukung Range, satu aliran kalau tidak. Dipakai
    // bagian video/audio YouTube (dua file paralel, masing-masing lewat
    // helper ini). `onSegmentDone` sengaja tidak diteruskan ke intake —
    // bagian tidak dipersist di record (resume mengunduh ulang bagian).
    func downloadFile(url: URL, probe: Probe, destination: URL, prefix: String, referrer: String?, cookies: String?, onBytes: @escaping @Sendable (Int64) -> Void) async throws -> Int64 {
        let total = probe.total ?? 0
        if probe.acceptRanges, total > 0 {
            var segments = Self.buildSegments(total: total, connections: Self.connections, prefix: prefix)
            return try await downloadSegments(
                url: url, destination: destination, segments: &segments,
                referrer: referrer, cookies: cookies, post: nil, postType: nil,
                onBytes: onBytes, onSegmentDone: { _, _ in })
        }
        return try await downloadWhole(
            url: url, destination: destination,
            referrer: referrer, cookies: cookies, post: nil, postType: nil, onBytes: onBytes)
    }

    // Unduh semua segmen yang belum selesai secara paralel (maks `connections`
    // jalan bersama), lalu gabung ke `destination`. Segmen yang gagal diulang
    // sekali; kalau masih gagal, seluruh unduhan gagal (intake menandai Error).
    // `onBytes` dipanggil per potongan data (thread-safe: sink yang dikunci).
    func downloadSegments(url: URL, destination: URL, segments: inout [Segment], referrer: String?, cookies: String?, post: String?, postType: String?, onBytes: @escaping @Sendable (Int64) -> Void, onSegmentDone: @escaping @Sendable (Int, Int64) -> Void) async throws -> Int64 {
        try? FileManager.default.createDirectory(at: Self.segmentsDir, withIntermediateDirectories: true)
        let total = segments.map(\.end).max().map { $0 + 1 } ?? 0
        // Salin pekerjaan ke array lokal: closure TaskGroup (@Sendable) tidak
        // boleh menangkap parameter inout.
        let jobs = segments.enumerated().filter { !$0.element.done }.map { ($0.offset, $0.element) }
        try await withThrowingTaskGroup(of: (Int, Int64).self) { group in
            for (index, segment) in jobs {
                group.addTask {
                    let received = try await self.downloadPart(
                        url: url,
                        range: segment.start...segment.end,
                        file: Self.segmentsDir.appendingPathComponent(segment.file),
                        referrer: referrer, cookies: cookies, post: post, postType: postType,
                        resumeFrom: segment.received,
                        onBytes: onBytes)
                    return (index, received)
                }
            }
            for try await (index, received) in group {
                segments[index].received = received
                segments[index].done = true
                onSegmentDone(index, received)
            }
        }
        // Gabung (urutan segmen) + hapus file segmen. Hapus dulu file tujuan
        // lama: createFile TIDAK memotong file yang sudah ada, jadi sisa
        // bytes usang bisa tertinggal di ujung hasil gabungan yang baru.
        try? FileManager.default.removeItem(at: destination)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: destination) else {
            throw NSError(domain: "MJRSegment", code: -2, userInfo: [NSLocalizedDescriptionKey: "Tidak bisa membuat file tujuan"])
        }
        defer { try? out.close() }
        var written: Int64 = 0
        for segment in segments {
            let part = Self.segmentsDir.appendingPathComponent(segment.file)
            guard let data = try? Data(contentsOf: part) else {
                throw NSError(domain: "MJRSegment", code: -3, userInfo: [NSLocalizedDescriptionKey: "File segmen hilang: \(segment.file)"])
            }
            try out.write(contentsOf: data)
            written += Int64(data.count)
            try? FileManager.default.removeItem(at: part)
        }
        guard total == 0 || written == total else {
            throw NSError(domain: "MJRSegment", code: -4, userInfo: [NSLocalizedDescriptionKey: "Ukuran hasil (\(written)) tidak sama dengan total (\(total))"])
        }
        return written
    }

    // Satu aliran utuh (tanpa Range): untuk server yang tidak mendukung
    // Range atau total yang tidak diketahui. Mengembalikan byte yang ditulis.
    func downloadWhole(url: URL, destination: URL, referrer: String?, cookies: String?, post: String?, postType: String?, onBytes: @escaping @Sendable (Int64) -> Void) async throws -> Int64 {
        try await downloadPart(
            url: url, range: nil, file: destination,
            referrer: referrer, cookies: cookies, post: post, postType: postType,
            resumeFrom: 0, onBytes: onBytes)
    }

    // Unduh daftar URL bagian (HLS) ke file-file bagian, lalu gabung ke
    // `destination` sesuai urutan. Dipakai untuk playlist HLS media.
    func downloadParts(urls: [URL], destination: URL, prefix: String, referrer: String?, cookies: String?, onBytes: @escaping @Sendable (Int64) -> Void) async throws -> Int64 {
        try? FileManager.default.createDirectory(at: Self.segmentsDir, withIntermediateDirectories: true)
        var partFiles: [URL] = []
        try await withThrowingTaskGroup(of: (Int, URL).self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask {
                    let file = Self.segmentsDir.appendingPathComponent("\(prefix)-part-\(index).seg")
                    _ = try await self.downloadPart(
                        url: url, range: nil, file: file,
                        referrer: referrer, cookies: cookies, post: nil, postType: nil,
                        resumeFrom: 0, onBytes: onBytes)
                    return (index, file)
                }
            }
            var collected: [(Int, URL)] = []
            for try await item in group { collected.append(item) }
            partFiles = collected.sorted { $0.0 < $1.0 }.map(\.1)
        }
        // Hapus dulu file tujuan lama (alasan sama seperti downloadSegments).
        try? FileManager.default.removeItem(at: destination)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: destination) else {
            throw NSError(domain: "MJRSegment", code: -2, userInfo: [NSLocalizedDescriptionKey: "Tidak bisa membuat file tujuan"])
        }
        defer { try? out.close() }
        var written: Int64 = 0
        for file in partFiles {
            guard let data = try? Data(contentsOf: file) else {
                throw NSError(domain: "MJRSegment", code: -3, userInfo: [NSLocalizedDescriptionKey: "File bagian hilang"])
            }
            try out.write(contentsOf: data)
            written += Int64(data.count)
            try? FileManager.default.removeItem(at: file)
        }
        return written
    }

    // MARK: - Satu bagian (Range atau utuh) via delegate

    private func downloadPart(url: URL, range: ClosedRange<Int64>?, file: URL, referrer: String?, cookies: String?, post: String?, postType: String?, resumeFrom: Int64, onBytes: @escaping @Sendable (Int64) -> Void) async throws -> Int64 {
        // Semua state yang berubah (handle, received, restart) dibuat DI DALAM
        // closure continuation, supaya tidak ada tangkapan non-Sendable di
        // jalur pembatalan Swift 6.
        let box = TaskBox()
        let (received, restartFromZero) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Int64, Bool), Error>) in
                if !FileManager.default.fileExists(atPath: file.path) {
                    FileManager.default.createFile(atPath: file.path, contents: nil)
                }
                guard let handle = try? FileHandle(forWritingTo: file) else {
                    continuation.resume(throwing: NSError(domain: "MJRSegment", code: -5, userInfo: [NSLocalizedDescriptionKey: "Tidak bisa membuka file segmen"]))
                    return
                }
                if resumeFrom == 0 {
                    // Unduhan segmen dari nol di file yang sudah ada (bekas
                    // percobaan lama): potong dulu supaya tidak ada sisa
                    // bytes usang di ujung.
                    try? handle.truncate(atOffset: 0)
                }
                try? handle.seek(toOffset: UInt64(max(0, resumeFrom)))
                var request = URLRequest(url: url)
                if let post {
                    request.httpMethod = "POST"
                    request.httpBody = post.data(using: .utf8)
                    if let postType { request.setValue(postType, forHTTPHeaderField: "Content-Type") }
                }
                if let cookies, !cookies.isEmpty { request.setValue(cookies, forHTTPHeaderField: "Cookie") }
                if let referrer, !referrer.isEmpty { request.setValue(referrer, forHTTPHeaderField: "Referer") }
                if let range {
                    request.setValue("bytes=\(range.lowerBound + resumeFrom)-\(range.upperBound)", forHTTPHeaderField: "Range")
                }
                var received = resumeFrom
                var restartFromZero = false
                var httpError: Error?
                let delegate = NativeDownloadDelegate(id: 0)
                delegate.onResponse = { http in
                    if http.statusCode >= 400 {
                        httpError = NSError(domain: "MJRSegment", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(http.statusCode)"])
                        return false
                    }
                    if http.statusCode == 200 && range != nil && resumeFrom > 0 {
                        // Server mengabaikan Range — mulai segmen dari nol.
                        restartFromZero = true
                        try? handle.truncate(atOffset: 0)
                        try? handle.seek(toOffset: 0)
                    }
                    return true
                }
                delegate.onData = { data in
                    try? handle.write(contentsOf: data)
                    received += Int64(data.count)
                    onBytes(Int64(data.count))
                }
                delegate.onComplete = { error in
                    try? handle.close()
                    if let httpError {
                        continuation.resume(throwing: httpError)
                    } else if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: (received, restartFromZero))
                    }
                }
                let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
                let task = session.dataTask(with: request)
                box.task = task
                if Task.isCancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
        if restartFromZero {
            // `received` menghitung dari file yang dipotong — hitung ulang
            // dari ukuran file sebenarnya supaya merge tidak salah.
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? received
            return size
        }
        return received
    }
}

// Kotak penampung URLSessionTask untuk pembatalan. Ditandai unchecked
// Sendable karena hanya ditulis sekali (saat task dibuat) dan dibaca saat
// pembatalan; balapan terburuknya adalah pembatalan yang terlewat, yang
// ditutup juga oleh cek Task.isCancelled di atas.
final class TaskBox: @unchecked Sendable {
    var task: URLSessionDataTask?
}
