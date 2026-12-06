import Foundation

// Intake unduhan minimal untuk app Mac native (v1).
// Menerima permintaan dari host native messaging (lewat NativeHostServer)
// dan mengunduhnya dengan URLSession ke folder Downloads user, dengan
// resume (Range), cookie dari browser, dan POST.
// Catatan jujur: ini BUKAN DownloadEngine penuh (multi-koneksi, segmen) —
// engine itu masih terikat DownloadStore iOS (UIKit) dan di-port di
// slice 2. Intake ini sengaja dibuat dengan protokol soket yang sama,
// jadi saat engine masuk, host tidak perlu berubah.
final class NativeDownloadIntake: NSObject {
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
    }

    private struct ActiveDownload {
        var task: URLSessionDataTask
        var session: URLSession
        var delegate: NativeDownloadDelegate
        var handle: FileHandle?
        var resumeFrom: Int64
        var pendingError: String?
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
    private var active: [Int: ActiveDownload] = [:]
    private var nextId = 1

    override init() {
        super.init()
        load()
    }

    // MARK: - Intake

    @discardableResult
    func addDownload(url: String, filename: String?, referrer: String?, cookies: String?, post: String?, postType: String?, title: String?) -> Int {
        lock.lock()
        let id = nextId
        nextId += 1
        let name = sanitizeFileName(filename ?? URL(string: url)?.lastPathComponent ?? title ?? "download")
        let destination = uniqueDestination(fileName: name)
        let record = Record(
            id: id, url: url, file: name, destination: destination.path,
            status: "Downloading", size: 0, received: 0, speed: 0, error: nil,
            createdAt: Date().timeIntervalSince1970,
            referrer: referrer, cookies: cookies, post: post, postType: postType)
        records.append(record)
        saveLocked()
        lock.unlock()
        startTask(record: record, resume: false)
        return id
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
        defer { lock.unlock() }
        guard let dl = active[id] else { return records.contains { $0.id == id } }
        dl.delegate.pausing = true
        dl.task.cancel()
        return true
    }

    func resume(id: Int) -> Bool {
        lock.lock()
        guard let record = records.first(where: { $0.id == id }) else {
            lock.unlock()
            return false
        }
        guard active[id] == nil else {
            lock.unlock()
            return true
        }
        guard record.status == "Paused" || record.status == "Error" else {
            lock.unlock()
            return false
        }
        updateLocked(id: id) { $0.status = "Downloading"; $0.error = nil; $0.speed = 0 }
        lock.unlock()
        startTask(record: record, resume: true)
        return true
    }

    func remove(id: Int) -> Bool {
        lock.lock()
        guard let record = records.first(where: { $0.id == id }) else {
            lock.unlock()
            return false
        }
        if let dl = active[id] {
            dl.delegate.pausing = true
            dl.task.cancel()
            active.removeValue(forKey: id)
            try? dl.handle?.close()
            dl.session.finishTasksAndInvalidate()
        }
        records.removeAll { $0.id == id }
        saveLocked()
        lock.unlock()
        try? FileManager.default.removeItem(atPath: record.destination)
        return true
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

    // MARK: - Mesin unduh

    private func startTask(record: Record, resume: Bool) {
        guard let url = URL(string: record.url), url.scheme == "http" || url.scheme == "https" else {
            update(id: record.id) { $0.status = "Error"; $0.error = "URL tidak valid" }
            return
        }
        var request = URLRequest(url: url)
        if let post = record.post {
            request.httpMethod = "POST"
            request.httpBody = post.data(using: .utf8)
            if let postType = record.postType {
                request.setValue(postType, forHTTPHeaderField: "Content-Type")
            }
        }
        if let cookies = record.cookies, !cookies.isEmpty {
            request.setValue(cookies, forHTTPHeaderField: "Cookie")
        }
        if let referrer = record.referrer, !referrer.isEmpty {
            request.setValue(referrer, forHTTPHeaderField: "Referer")
        }
        var resumeFrom: Int64 = 0
        var handle: FileHandle?
        if resume,
           let attrs = try? FileManager.default.attributesOfItem(atPath: record.destination),
           let size = attrs[.size] as? Int64, size > 0 {
            resumeFrom = size
            request.setValue("bytes=\(size)-", forHTTPHeaderField: "Range")
            handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: record.destination))
            try? handle?.seek(toOffset: UInt64(size))
        } else {
            FileManager.default.createFile(atPath: record.destination, contents: nil)
            handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: record.destination))
        }
        guard let handle else {
            update(id: record.id) { $0.status = "Error"; $0.error = "Tidak bisa membuat file tujuan" }
            return
        }
        let delegate = NativeDownloadDelegate(id: record.id)
        delegate.intake = self
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        lock.lock()
        active[record.id] = ActiveDownload(
            task: task, session: session, delegate: delegate, handle: handle,
            resumeFrom: resumeFrom, pendingError: nil,
            lastTick: Date().timeIntervalSince1970, bytesSinceTick: 0)
        lock.unlock()
        delegate.onResponse = { [weak self] http in self?.handleResponse(id: record.id, http: http) ?? false }
        delegate.onData = { [weak self] data in self?.handleData(id: record.id, data: data) }
        delegate.onComplete = { [weak self] error in self?.handleComplete(id: record.id, error: error) }
        task.resume()
    }

    // Dipanggil dari antrean delegate (bukan main actor) — semua akses state dikunci.
    private func handleResponse(id: Int, http: HTTPURLResponse) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var record = records.first(where: { $0.id == id }),
              var dl = active[id] else {
            return false
        }
        if http.statusCode >= 400 {
            record.status = "Error"
            record.error = "HTTP \(http.statusCode)"
            dl.pendingError = record.error
            active[id] = dl
            updateLocked(id: id) { $0.status = "Error"; $0.error = record.error }
            return false
        }
        if let lengthString = http.value(forHTTPHeaderField: "Content-Length"),
           let length = Int64(lengthString) {
            record.size = http.statusCode == 206 ? dl.resumeFrom + length : length
        }
        if http.statusCode == 200 && dl.resumeFrom > 0 {
            // Server mengabaikan Range — mulai dari nol.
            try? dl.handle?.truncate(atOffset: 0)
            try? dl.handle?.seek(toOffset: 0)
            record.received = 0
            dl.resumeFrom = 0
            active[id] = dl
        }
        updateLocked(id: id) { $0.size = record.size; $0.received = record.received }
        return true
    }

    private func handleData(id: Int, data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard var record = records.first(where: { $0.id == id }),
              var dl = active[id] else {
            return
        }
        if let handle = dl.handle {
            try? handle.write(contentsOf: data)
        }
        record.received += Int64(data.count)
        dl.bytesSinceTick += Int64(data.count)
        let now = Date().timeIntervalSince1970
        if now - dl.lastTick >= 1.0 {
            record.speed = Double(dl.bytesSinceTick) / max(0.1, now - dl.lastTick)
            dl.bytesSinceTick = 0
            dl.lastTick = now
        }
        active[id] = dl
        updateLocked(id: id) { $0.received = record.received; $0.speed = record.speed }
    }

    private func handleComplete(id: Int, error: Error?) {
        lock.lock()
        guard var record = records.first(where: { $0.id == id }),
              let dl = active[id] else {
            lock.unlock()
            return
        }
        active.removeValue(forKey: id)
        try? dl.handle?.close()
        dl.session.finishTasksAndInvalidate()
        if dl.delegate.pausing {
            record.status = "Paused"
        } else if let error {
            record.status = "Error"
            record.error = dl.pendingError ?? error.localizedDescription
        } else {
            record.status = "Complete"
            record.speed = 0
            if record.size == 0 { record.size = record.received }
        }
        updateLocked(id: id) { $0.status = record.status; $0.error = record.error; $0.speed = record.speed; $0.size = record.size }
        lock.unlock()
    }

    // MARK: - Bantuan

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
        // `received` dari ukuran file parsial supaya resume tetap bisa.
        for index in records.indices {
            if records[index].status == "Downloading" {
                records[index].status = "Paused"
                records[index].speed = 0
            }
            if records[index].status == "Paused" || records[index].status == "Error" {
                if let size = try? FileManager.default.attributesOfItem(atPath: records[index].destination)[.size] as? Int64 {
                    records[index].received = size
                }
            }
        }
        saveLocked()
    }
}

// Delegate URLSession per unduhan: potongan data datang di antrean delegate,
// lalu diteruskan ke intake lewat closure.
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
