import Foundation

// Intake unduhan untuk app Mac native (v3).
// Satu unduhan = satu Task async: probe -> segmen paralel (8 koneksi,
// Range resume, merge) atau satu aliran kalau server tidak mendukung Range.
// HLS (.m3u8 tanpa enkripsi) diunduh per segmen lalu digabung jadi .ts.
// YouTube (kind "youtube"): video + audio diunduh paralel sebagai dua
// bagian, lalu di-merge jadi satu .mp4 (NativeMediaMuxer); kalau mux
// gagal, kedua file disimpan terpisah ala app iOS.
// API ke host tetap sama seperti v1 (addDownload / act / recent), jadi
// host native messaging tidak perlu berubah.
final class NativeDownloadIntake: NSObject, @unchecked Sendable {
    // @unchecked Sendable: semua mutable state dijaga `lock` (NSLock) dan kelas ini
    // memang dirancang dipanggil dari thread mana pun (noteBytes/noteSegmentDone).
    static let shared = NativeDownloadIntake()

    struct Record: Codable {
        var id: Int
        var url: String
        var file: String
        var destination: String
        var status: String // Downloading | Complete | Error | Paused
        var size: Int64
        var received: Int64
        var speed: Double
        var error: String?
        var createdAt: Double
        var referrer: String?
        var cookies: String?
        var post: String?
        var postType: String?
        var kind: String // "file" | "hls" | "youtube"
        var total: Int64
        var segments: [NativeSegmentedDownloader.Segment]
        /// URL audio pasangan (YouTube adaptive) — nil untuk file tunggal.
        var audioURL: String?
    }

    private struct ProgressState {
        var lastTick: Double
        var bytesSinceTick: Int64
    }

    static var supportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("MJR Browser")
    }

    private var storeFile: URL { Self.supportDir.appendingPathComponent("native-downloads.json") }
    private var downloadsDir: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
    }

    private let lock = NSLock()
    private var records: [Record] = []
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var pausingIds: Set<Int> = []
    private var progress: [Int: ProgressState] = [:]
    private var nextId = 1

    override init() {
        super.init()
        load()
    }

    // MARK: - Intake

    @discardableResult
    func addDownload(url: String, filename: String?, referrer: String?, cookies: String?, post: String?, postType: String?, title: String?, kind: String = "file", audioURL: String? = nil) -> Int {
        lock.lock()
        let id = nextId
        nextId += 1
        let name = sanitizeFileName(filename ?? URL(string: url)?.lastPathComponent ?? title ?? "download")
        let destination = uniqueDestination(fileName: name)
        let record = Record(
            id: id, url: url, file: name, destination: destination.path,
            status: "Downloading", size: 0, received: 0, speed: 0, error: nil,
            createdAt: Date().timeIntervalSince1970,
            referrer: referrer, cookies: cookies, post: post, postType: postType,
            kind: kind, total: 0, segments: [], audioURL: audioURL)
        records.append(record)
        saveLocked()
        lock.unlock()
        startTask(record: record)
        return id
    }

    private func startTask(record: Record) {
        let task = Task {
            await self.runDownload(id: record.id)
        }
        lock.lock()
        tasks[record.id] = task
        lock.unlock()
    }

    private func runDownload(id: Int) async {
        guard let record = getRecord(id: id) else { return }
        do {
            if record.kind == "hls" {
                try await runHLS(record: record)
            } else if record.kind == "youtube" {
                try await runYouTube(record: record)
            } else {
                try await runFile(record: record)
            }
            update(id: id) { $0.status = "Complete"; $0.speed = 0; if $0.size == 0 { $0.size = $0.received } }
        } catch is CancellationError {
            // Dijeda (pause) atau dihapus — status sudah diatur pemanggil.
        } catch {
            let wasPausing = lock.withLock { pausingIds.contains(id) }
            if wasPausing {
                update(id: id) { $0.status = "Paused"; $0.speed = 0 }
            } else {
                update(id: id) { $0.status = "Error"; $0.error = error.localizedDescription; $0.speed = 0 }
            }
        }
        lock.withLock {
            tasks.removeValue(forKey: id)
            pausingIds.remove(id)
            progress.removeValue(forKey: id)
        }
    }

    // MARK: - Unduhan file (segmen)

    private func runFile(record: Record) async throws {
        guard let url = URL(string: record.url), url.scheme == "http" || url.scheme == "https" else {
            throw NSError(domain: "MJRIntake", code: -1, userInfo: [NSLocalizedDescriptionKey: "URL tidak valid"])
        }
        let downloader = NativeSegmentedDownloader()
        let sink = NativeProgressSink(intake: self, id: record.id)
        let onBytes: @Sendable (Int64) -> Void = { [sink] bytes in sink.report(bytes: bytes) }
        let onSegmentDone: @Sendable (Int, Int64) -> Void = { [sink] index, received in sink.segmentDone(index: index, received: received) }
        var segments = record.segments
        if segments.isEmpty {
            let probe = try await NativeSegmentedDownloader.probe(
                url: url, referrer: record.referrer, cookies: record.cookies,
                post: record.post, postType: record.postType)
            update(id: record.id) { record in
                record.total = probe.total ?? 0
                record.size = probe.total ?? 0
                if let name = probe.fileName, record.file == "download" {
                    record.file = sanitizeFileName(name)
                }
            }
            let total = probe.total ?? 0
            if probe.acceptRanges, total > 0 {
                segments = NativeSegmentedDownloader.buildSegments(total: total, connections: NativeSegmentedDownloader.connections, prefix: "dl-\(record.id)")
                update(id: record.id) { $0.segments = segments }
                // Hitung ulang `received` dari segmen yang sudah ada (resume).
                var received: Int64 = 0
                for segment in segments {
                    let size = (try? FileManager.default.attributesOfItem(atPath: NativeSegmentedDownloader.segmentsDir.appendingPathComponent(segment.file).path)[.size] as? Int64) ?? 0
                    received += min(size, segment.end - segment.start + 1)
                }
                update(id: record.id) { $0.received = received }
            } else {
                // Tanpa Range / tanpa total: satu aliran utuh.
                _ = try await downloader.downloadWhole(
                    url: url, destination: URL(fileURLWithPath: record.destination),
                    referrer: record.referrer, cookies: record.cookies,
                    post: record.post, postType: record.postType, onBytes: onBytes)
                update(id: record.id) { $0.received = (try? FileManager.default.attributesOfItem(atPath: record.destination)[.size] as? Int64) ?? $0.received }
                return
            }
        }
        let destination = URL(fileURLWithPath: record.destination)
        _ = try await downloader.downloadSegments(
            url: url, destination: destination, segments: &segments,
            referrer: record.referrer, cookies: record.cookies,
            post: record.post, postType: record.postType,
            onBytes: onBytes, onSegmentDone: onSegmentDone)
        update(id: record.id) { $0.segments = segments }
    }

    // MARK: - HLS (.m3u8 tanpa enkripsi -> .ts)

    private func runHLS(record: Record) async throws {
        guard let playlistURL = URL(string: record.url) else {
            throw NSError(domain: "MJRIntake", code: -1, userInfo: [NSLocalizedDescriptionKey: "URL playlist tidak valid"])
        }
        let playlist = try await NativeVideoLookup.fetchText(
            url: playlistURL, referrer: record.referrer, cookies: record.cookies)
        // Master playlist -> pilih varian terbaik, lalu ambil playlist medianya.
        var mediaPlaylist = playlist
        var baseURL = playlistURL
        if let variants = NativeVideoLookup.parseMasterPlaylist(playlist, base: playlistURL), !variants.isEmpty {
            guard let best = variants.first, let variantURL = URL(string: best.url) else {
                throw NSError(domain: "MJRIntake", code: -2, userInfo: [NSLocalizedDescriptionKey: "Tidak ada varian HLS"])
            }
            mediaPlaylist = try await NativeVideoLookup.fetchText(url: variantURL, referrer: record.referrer, cookies: record.cookies)
            baseURL = variantURL
        }
        let partURLs = try NativeVideoLookup.parseMediaPlaylist(mediaPlaylist, base: baseURL)
        guard !partURLs.isEmpty else {
            throw NSError(domain: "MJRIntake", code: -3, userInfo: [NSLocalizedDescriptionKey: "Playlist HLS kosong"])
        }
        update(id: record.id) { $0.total = Int64(partURLs.count); $0.size = 0 }
        let downloader = NativeSegmentedDownloader()
        let sink = NativeProgressSink(intake: self, id: record.id)
        let onBytes: @Sendable (Int64) -> Void = { [sink] bytes in sink.report(bytes: bytes) }
        let written = try await downloader.downloadParts(
            urls: partURLs, destination: URL(fileURLWithPath: record.destination),
            prefix: "hls-\(record.id)", referrer: record.referrer, cookies: record.cookies, onBytes: onBytes)
        update(id: record.id) { $0.received = written; $0.size = written }
    }

    // MARK: - YouTube (video+audio -> merge jadi satu .mp4)

    // Video dan audio diunduh paralel sebagai dua bagian (masing-masing
    // lewat engine segmen), lalu di-merge NativeMediaMuxer (passthrough
    // cepat; fallback re-encode H.264 untuk VP9/AV1). Kalau mux gagal
    // total (mis. audio Opus tidak bisa masuk MP4), kedua file disimpan
    // terpisah — sama seperti fallback app iOS. Resume job YouTube
    // mengunduh ulang kedua bagian dari awal (bagian tidak dipersist
    // di record).
    private func runYouTube(record: Record) async throws {
        guard let videoURL = URL(string: record.url),
              videoURL.scheme == "http" || videoURL.scheme == "https" else {
            throw NSError(domain: "MJRIntake", code: -1, userInfo: [NSLocalizedDescriptionKey: "URL video tidak valid"])
        }
        let audioURLString = record.audioURL
        let audioURL = audioURLString.flatMap(URL.init(string:))
        let downloader = NativeSegmentedDownloader()
        let sink = NativeProgressSink(intake: self, id: record.id)
        let onBytes: @Sendable (Int64) -> Void = { [sink] bytes in sink.report(bytes: bytes) }
        let videoProbe = try await NativeSegmentedDownloader.probe(
            url: videoURL, referrer: record.referrer, cookies: record.cookies,
            post: nil, postType: nil)
        // NB: `audioURL.map { try await ... }` tidak ke-compile di Swift 6.2 —
        // compiler memilih overload `map` sinkron dan menolak closure async.
        // if-let eksplisit, tanpa tebak-tebakan overload.
        let audioProbe: NativeSegmentedDownloader.Probe?
        if let audioURL {
            audioProbe = try await NativeSegmentedDownloader.probe(
                url: audioURL, referrer: record.referrer, cookies: record.cookies,
                post: nil, postType: nil)
        } else {
            audioProbe = nil
        }
        let videoTotal = videoProbe.total ?? 0
        let audioTotal = audioProbe?.total ?? 0
        update(id: record.id) { $0.total = videoTotal + audioTotal; $0.size = videoTotal + audioTotal }
        // Ekstensi bagian audio dari mime hasil probe (Opus = webm).
        let audioExt = (audioProbe?.mimeType == "audio/webm" || audioProbe?.mimeType == "video/webm") ? "webm" : "m4a"
        let videoPart = NativeSegmentedDownloader.segmentsDir.appendingPathComponent("yt-\(record.id)-video.mp4")
        let audioPart = NativeSegmentedDownloader.segmentsDir.appendingPathComponent("yt-\(record.id)-audio.\(audioExt)")
        let referrer = record.referrer
        let cookies = record.cookies
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await downloader.downloadFile(
                    url: videoURL, probe: videoProbe, destination: videoPart,
                    prefix: "yt-\(record.id)-v", referrer: referrer, cookies: cookies, onBytes: onBytes)
            }
            if let audioURL, let audioProbe {
                group.addTask {
                    try await downloader.downloadFile(
                        url: audioURL, probe: audioProbe, destination: audioPart,
                        prefix: "yt-\(record.id)-a", referrer: referrer, cookies: cookies, onBytes: onBytes)
                }
            }
            try await group.waitForAll()
        }
        let destination = URL(fileURLWithPath: record.destination)
        try? FileManager.default.removeItem(at: destination)
        if let _ = audioURL, FileManager.default.fileExists(atPath: audioPart.path) {
            do {
                try await NativeMediaMuxer.muxOrTranscode(
                    videoFile: videoPart, audioFile: audioPart, outputFile: destination)
                try? FileManager.default.removeItem(at: videoPart)
                try? FileManager.default.removeItem(at: audioPart)
            } catch {
                // Mux gagal: simpan dua file terpisah (fallback ala iOS).
                try? FileManager.default.moveItem(at: videoPart, to: destination)
                let base = (record.file as NSString).deletingPathExtension
                let audioDestination = downloadsDir.appendingPathComponent("\(base) (audio).\(audioExt)")
                try? FileManager.default.moveItem(at: audioPart, to: audioDestination)
            }
        } else {
            try? FileManager.default.moveItem(at: videoPart, to: destination)
        }
        update(id: record.id) {
            $0.received = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? $0.received
        }
    }

    // MARK: - Progres (dipanggil dari sink, thread apa pun — dikunci)

    func noteBytes(id: Int, bytes: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].received += bytes
        var state = progress[id] ?? ProgressState(lastTick: Date().timeIntervalSince1970, bytesSinceTick: 0)
        state.bytesSinceTick += bytes
        let now = Date().timeIntervalSince1970
        if now - state.lastTick >= 1.0 {
            records[index].speed = Double(state.bytesSinceTick) / max(0.1, now - state.lastTick)
            state.bytesSinceTick = 0
            state.lastTick = now
        }
        progress[id] = state
    }

    func noteSegmentDone(id: Int, index: Int, received: Int64) {
        lock.lock()
        defer { lock.unlock() }
        guard let recordIndex = records.firstIndex(where: { $0.id == id }),
              records[recordIndex].segments.indices.contains(index) else {
            return
        }
        records[recordIndex].segments[index].received = received
        records[recordIndex].segments[index].done = true
        saveLocked()
    }

    // MARK: - Aksi popup (pause / resume / remove)

    func act(_ act: String, id: Int) -> Bool {
        switch act {
        case "pause": return pause(id: id)
        case "resume": return resume(id: id)
        case "remove": return remove(id: id)
        default: return false
        }
    }

    func pause(id: Int) -> Bool {
        lock.lock()
        guard records.contains(where: { $0.id == id }) else {
            lock.unlock()
            return false
        }
        pausingIds.insert(id)
        let task = tasks[id]
        lock.unlock()
        task?.cancel()
        // Kalau task sudah selesai / tidak ada, tandai langsung.
        if task == nil {
            update(id: id) { if $0.status == "Downloading" { $0.status = "Paused"; $0.speed = 0 } }
        }
        return true
    }

    func resume(id: Int) -> Bool {
        lock.lock()
        guard let record = records.first(where: { $0.id == id }) else {
            lock.unlock()
            return false
        }
        guard tasks[id] == nil else {
            lock.unlock()
            return true
        }
        guard record.status == "Paused" || record.status == "Error" else {
            lock.unlock()
            return false
        }
        updateLocked(id: id) { $0.status = "Downloading"; $0.error = nil; $0.speed = 0 }
        lock.unlock()
        startTask(record: record)
        return true
    }

    func remove(id: Int) -> Bool {
        lock.lock()
        guard let record = records.first(where: { $0.id == id }) else {
            lock.unlock()
            return false
        }
        pausingIds.insert(id)
        let task = tasks[id]
        tasks.removeValue(forKey: id)
        records.removeAll { $0.id == id }
        saveLocked()
        lock.unlock()
        task?.cancel()
        try? FileManager.default.removeItem(atPath: record.destination)
        for segment in record.segments {
            try? FileManager.default.removeItem(at: NativeSegmentedDownloader.segmentsDir.appendingPathComponent(segment.file))
        }
        // Bagian YouTube (video+audio) tidak ada di record.segments.
        try? FileManager.default.removeItem(at: NativeSegmentedDownloader.segmentsDir.appendingPathComponent("yt-\(record.id)-video.mp4"))
        try? FileManager.default.removeItem(at: NativeSegmentedDownloader.segmentsDir.appendingPathComponent("yt-\(record.id)-audio.m4a"))
        try? FileManager.default.removeItem(at: NativeSegmentedDownloader.segmentsDir.appendingPathComponent("yt-\(record.id)-audio.webm"))
        return true
    }

    // MARK: - Daftar untuk UI tabel unduhan (slice 2)

    /// Snapshot semua record (aman thread — dikunci) untuk UI tabel
    /// unduhan native. Intake bukan ObservableObject, jadi view model
    /// memanggil ini berkala (polling 0,5 detik selagi jendela Unduhan
    /// terbuka).
    func allRecords() -> [Record] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }

    // MARK: - Daftar recent untuk popup ekstensi

    func recent(filter: String, search: String, limit: Int) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let words = search.lowercased().split(separator: " ").map(String.init).filter { !$0.isEmpty }
        func matches(_ record: Record) -> Bool {
            guard words.allSatisfy({ record.file.lowercased().contains($0) || record.url.lowercased().contains($0) }) else {
                return false
            }
            switch filter {
            case "running": return record.status == "Downloading"
            case "done": return record.status == "Complete"
            case "failed": return record.status == "Error"
            default: return true
            }
        }
        let matching = records.filter(matches)
        var counts: [String: Int] = ["all": matching.count, "running": 0, "done": 0, "failed": 0]
        for record in matching {
            if record.status == "Downloading" { counts["running", default: 0] += 1 }
            else if record.status == "Complete" { counts["done", default: 0] += 1 }
            else if record.status == "Error" { counts["failed", default: 0] += 1 }
        }
        let rows = matching.sorted { $0.id > $1.id }.prefix(max(0, limit)).map { record -> [String: Any] in
            ["id": record.id, "file": record.file, "url": record.url, "status": record.status,
             "size": record.size, "received": record.received, "speed": record.speed]
        }
        let running = records.filter { $0.status == "Downloading" }.count
        let speed = records.filter { $0.status == "Downloading" }.reduce(0.0) { $0 + $1.speed }
        return ["downloads": rows, "counts": counts, "running": running, "speed": speed, "icons": [:], "share": false]
    }

    // MARK: - Bantuan

    private func getRecord(id: Int) -> Record? {
        lock.lock()
        defer { lock.unlock() }
        return records.first { $0.id == id }
    }

    private func update(id: Int, _ mutate: (inout Record) -> Void) {
        lock.lock()
        updateLocked(id: id, mutate)
        lock.unlock()
    }

    // Panggil hanya saat lock sudah dipegang.
    private func updateLocked(id: Int, _ mutate: (inout Record) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        mutate(&records[index])
        saveLocked()
    }

    private func sanitizeFileName(_ name: String) -> String {
        var out = name
        for bad in ["/", "\\", ":"] {
            out = out.replacingOccurrences(of: bad, with: "_")
        }
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.isEmpty { out = "download" }
        if out.count > 200 { out = String(out.prefix(200)) }
        return out
    }

    private func uniqueDestination(fileName: String) -> URL {
        var url = downloadsDir.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            url = downloadsDir.appendingPathComponent(candidate)
            if !FileManager.default.fileExists(atPath: url.path) { return url }
            n += 1
        }
    }

    // MARK: - Persistensi

    private func saveLocked() {
        try? FileManager.default.createDirectory(at: Self.supportDir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: storeFile, options: [.atomic])
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeFile),
              let loaded = try? JSONDecoder().decode([Record].self, from: data) else {
            return
        }
        records = loaded
        nextId = (records.map(\.id).max() ?? 0) + 1
        // Unduhan yang terputus saat app mati: tandai Paused + hitung ulang
        // `received` dari file segmen yang sudah ada supaya resume tetap bisa.
        for index in records.indices {
            if records[index].status == "Downloading" {
                records[index].status = "Paused"
                records[index].speed = 0
            }
            if records[index].status == "Paused" || records[index].status == "Error" {
                var received: Int64 = 0
                for segmentIndex in records[index].segments.indices {
                    let segment = records[index].segments[segmentIndex]
                    let length = segment.end - segment.start + 1
                    let size = (try? FileManager.default.attributesOfItem(atPath: NativeSegmentedDownloader.segmentsDir.appendingPathComponent(segment.file).path)[.size] as? Int64) ?? 0
                    let have = min(size, length)
                    records[index].segments[segmentIndex].received = have
                    records[index].segments[segmentIndex].done = have >= length
                    received += have
                }
                if !records[index].segments.isEmpty {
                    records[index].received = received
                } else if let size = try? FileManager.default.attributesOfItem(atPath: records[index].destination)[.size] as? Int64 {
                    records[index].received = size
                }
            }
        }
        saveLocked()
    }
}

// Penampung progres yang aman dipakai dari closure @Sendable: yang
// dipegang hanya weak intake + id, dan semua mutasi lewat lock intake.
final class NativeProgressSink: @unchecked Sendable {
    weak var intake: NativeDownloadIntake?
    let id: Int

    init(intake: NativeDownloadIntake, id: Int) {
        self.intake = intake
        self.id = id
    }

    func report(bytes: Int64) {
        intake?.noteBytes(id: id, bytes: bytes)
    }

    func segmentDone(index: Int, received: Int64) {
        intake?.noteSegmentDone(id: id, index: index, received: received)
    }
}

// Delegate URLSession per unduhan/bagian: potongan data datang di antrean
// delegate, lalu diteruskan ke intake/downloader lewat closure.
final class NativeDownloadDelegate: NSObject, URLSessionDataDelegate {
    weak var intake: NativeDownloadIntake?
    let id: Int
    var pausing = false
    var onResponse: ((HTTPURLResponse) -> Bool)?
    var onData: ((Data) -> Void)?
    var onComplete: ((Error?) -> Void)?

    init(id: Int) {
        self.id = id
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse {
            completionHandler((onResponse?(http) ?? true) ? .allow : .cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        onData?(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        onComplete?(error)
    }
}
