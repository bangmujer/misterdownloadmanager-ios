import Foundation
import CryptoKit

struct ProbeResult {
    var totalBytes: Int64?
    var acceptRanges: Bool
    var fileName: String?
    var mimeType: String?
    var finalURL: URL
}

/// Token-bucket-ish throttler shared by all segments of one download.
final class SpeedLimiter {
    private let limitBytesPerSec: Int64
    private var windowStart = Date()
    private var windowBytes: Int64 = 0
    private let lock = NSLock()
    init(limitKBps: Int) { limitBytesPerSec = Int64(limitKBps) * 1024 }
    var isLimited: Bool { limitBytesPerSec > 0 }
    func throttle(bytes: Int) {
        guard isLimited else { return }
        lock.lock()
        let now = Date()
        let elapsed = now.timeIntervalSince(windowStart)
        if elapsed >= 1 { windowStart = now; windowBytes = 0 }
        windowBytes += Int64(bytes)
        let expected = Double(windowBytes) / Double(limitBytesPerSec)
        let spent = Date().timeIntervalSince(windowStart)
        lock.unlock()
        if expected > spent {
            Thread.sleep(forTimeInterval: expected - spent)
        }
    }
}

/// Satu sesi background bersama untuk semua segmen semua unduhan,
/// supaya unduhan diteruskan daemon sistem (nsurlsessiond) walau
/// app pindah ke background atau dibunuh iOS — dan Live Activity
/// tinggal menampilkan progresnya.
///
/// Pola yang dipertahankan dari sesi foreground lama (yang membuat
/// unduhan cepat): delegate konkuren + UA browser + segmen Range.
/// Yang berubah hanya siapa yang menjalankan transfernya. Kunci:
/// `isDiscretionary = false` (tugas langsung jalan, tidak ditunda
/// sistem) dan `httpMaximumConnectionsPerHost` setinggi slider
/// koneksi (satu sesi bersama harus tetap boleh membuka banyak
/// koneksi ke satu host, seperti dulu satu sesi per segmen).
///
/// Satu-satunya delegate untuk sesi ini, hidup selama proses.
/// Record per task (handle file, continuation, hitungan byte)
/// dicari lewat `taskIdentifier`; tugas yang callback-nya tiba
/// tanpa record (tugas yatim dari peluncuran sebelumnya — app
/// dibunuh saat download jalan) langsung dibatalkan, karena tidak
/// ada pemiliknya di proses ini. Byte yang sudah tertulis di file
/// segmen/.part tetap utuh dan dipakai lagi saat resume, yang
/// menghitung ulang dari ukuran file di disk.
final class BackgroundDownloadDelegate: NSObject, URLSessionDataDelegate {
    static let shared = BackgroundDownloadDelegate()

    /// Keadaan satu task yang sedang berjalan. Class (bukan struct)
    /// supaya callback delegate dan pemasang continuation berbagi
    /// keadaan yang sama; semua akses lewat `lock`.
    final class Record {
        let fileHandle: FileHandle
        let onBytes: ((Int64) -> Void)?
        let limiter: SpeedLimiter?
        let writeLock = NSLock()
        var continuation: CheckedContinuation<Int64, Error>?
        var bytesWritten: Int64 = 0
        var responseError: Error?
        /// Hasil akhir yang tiba SEBELUM continuation dipasang
        /// (cancel datang di antara attach dan resume): disimpan
        /// supaya pemasang continuation langsung melanjutkannya dan
        /// tidak pernah menggantung.
        var terminalError: Error?
        var terminalBytes: Int64?
        var finished = false

        init(fileHandle: FileHandle, onBytes: ((Int64) -> Void)?, limiter: SpeedLimiter?) {
            self.fileHandle = fileHandle
            self.onBytes = onBytes
            self.limiter = limiter
        }
    }

    private var records: [Int: Record] = [:]
    private let lock = NSLock()

    var activeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return records.count
    }

    func attach(taskIdentifier: Int, record: Record) {
        lock.lock(); defer { lock.unlock() }
        records[taskIdentifier] = record
    }

    /// Pasang continuation untuk task; kalau hasil akhirnya sudah
    /// tiba lebih dulu, lanjutkan langsung.
    func installContinuation(_ continuation: CheckedContinuation<Int64, Error>, for taskIdentifier: Int) {
        var outcome: Result<Int64, Error>?
        lock.lock()
        if let record = records[taskIdentifier] {
            if record.finished {
                outcome = record.terminalError.map { .failure($0) } ?? .success(record.terminalBytes ?? record.bytesWritten)
                records[taskIdentifier] = nil
            } else {
                record.continuation = continuation
            }
        }
        lock.unlock()
        switch outcome {
        case .success(let bytes): continuation.resume(returning: bytes)
        case .failure(let error): continuation.resume(throwing: error)
        case nil: break
        }
    }

    private func finishRecord(_ record: Record, taskIdentifier: Int, error: Error?, bytes: Int64) {
        var continuation: CheckedContinuation<Int64, Error>?
        lock.lock()
        if let installed = record.continuation {
            record.continuation = nil
            records[taskIdentifier] = nil
            continuation = installed
        } else if !record.finished {
            record.finished = true
            record.terminalError = error
            record.terminalBytes = bytes
        }
        // Sudah finished tanpa continuation yang terpasang: hasil
        // akhir sudah disimpan untuk installContinuation; tidak ada
        // yang dilakukan lagi (didComplete hanya datang sekali).
        lock.unlock()
        if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume(returning: bytes)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        let record = records[dataTask.taskIdentifier]
        lock.unlock()
        guard let record else {
            // Tugas yatim: tidak ada pemilik di proses ini.
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            MDMLog("[DL] SEGMENT status=\(code) mime=\((response as? HTTPURLResponse)?.mimeType ?? "-")")
            lock.lock()
            record.responseError = NSError(domain: "MDMDownload", code: code, userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(code)"])
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let record = records[dataTask.taskIdentifier]
        lock.unlock()
        guard let record else {
            dataTask.cancel()
            return
        }
        // URLSession menyerikan callback per task, tapi kunci tulis
        // per record menjaga seek+write tetap atomik apa pun antreannya.
        record.writeLock.lock()
        do {
            try record.fileHandle.seekToEnd()
            try record.fileHandle.write(contentsOf: data)
        } catch {
            record.writeLock.unlock()
            lock.lock()
            record.responseError = error
            lock.unlock()
            dataTask.cancel()
            return
        }
        record.writeLock.unlock()
        lock.lock()
        record.bytesWritten += Int64(data.count)
        lock.unlock()
        record.limiter?.throttle(bytes: data.count)
        record.onBytes?(Int64(data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let record = records[task.taskIdentifier]
        lock.unlock()
        guard let record else { return }
        try? record.fileHandle.close()
        // Error respons yang tercatat HARUS menang atas error task:
        // saat didReceive membatalkan task untuk respons non-2xx
        // (mis. signed URL googlevideo kedaluwarsa -> HTTP 403),
        // error task-nya hanya NSURLErrorCancelled (-999) yang
        // dibaca pemanggil sebagai "jeda pengguna" dan ditolak
        // retry. Memunculkan error HTTP yang sebenarnya mengubah
        // jeda-palsu yang diam-diam itu menjadi kegagalan yang
        // terlihat dengan penyebab yang benar.
        lock.lock()
        let responseError = record.responseError
        let bytesWritten = record.bytesWritten
        lock.unlock()
        if let responseError {
            MDMLog("[DL] END bytes=\(bytesWritten) error=\(responseError.localizedDescription)")
            finishRecord(record, taskIdentifier: task.taskIdentifier, error: responseError, bytes: bytesWritten)
        } else if let error {
            // Jeda pengguna membatalkan task (-999); dicatat sebagai
            // cancel, bukan kegagalan, supaya log tes perangkat jujur.
            if (error as NSError).code == NSURLErrorCancelled {
                MDMLog("[DL] END bytes=\(bytesWritten) cancelled")
            } else {
                MDMLog("[DL] END bytes=\(bytesWritten) error=\(error.localizedDescription)")
            }
            finishRecord(record, taskIdentifier: task.taskIdentifier, error: error, bytes: bytesWritten)
        } else {
            MDMLog("[DL] END bytes=\(bytesWritten) done")
            finishRecord(record, taskIdentifier: task.taskIdentifier, error: nil, bytes: bytesWritten)
        }
    }

    /// Semua event sesi background selesai diproses: serahkan
    /// kembali kontrol ke sistem lewat completion handler yang
    /// dititipkan AppDelegate.
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let handler = BackgroundDownloadSession.takeBackgroundCompletionHandler() {
            MDMLog("[DL] event sesi background selesai")
            handler()
        }
    }
}

/// Pemegang sesi background bersama + completion handler event-nya.
/// Sesi dibuat sekali per proses; dibuat ulang hanya kalau sidik
/// pengaturan (proxy/Wi-Fi/koneksi) berubah DAN tidak ada task
/// aktif — perubahan pengaturan di tengah unduhan berlaku untuk
/// unduhan berikutnya, bukan yang sedang jalan.
enum BackgroundDownloadSession {
    static let identifier = "com.bangmujer.misterdownloadmanager.downloads"

    private static let lock = NSLock()
    private static var session: URLSession?
    private static var fingerprint: String?
    private static var backgroundCompletionHandler: (() -> Void)?

    static func session(settings: AppSettings) -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        let fp = fingerprint(settings: settings)
        if let existing = session, fp == fingerprint {
            return existing
        }
        if session == nil || BackgroundDownloadDelegate.shared.activeCount == 0 {
            session?.invalidateAndCancel()
            let config = DownloadEngine.backgroundSessionConfiguration(settings: settings)
            // Antrean delegate konkuren: callback segmen yang berbeda
            // boleh jalan bersamaan (ini yang membuat pola MDM cepat);
            // callback untuk satu task tetap diserikan URLSession.
            // Batas 64 menampung slider koneksi 1-60 + tugas probe
            // tanpa antrean yang tersumbat Thread.sleep limiter.
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 64
            queue.qualityOfService = .utility
            session = URLSession(configuration: config, delegate: BackgroundDownloadDelegate.shared, delegateQueue: queue)
            fingerprint = fp
        }
        return session!
    }

    static func storeBackgroundCompletionHandler(_ handler: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        backgroundCompletionHandler = handler
    }

    static func takeBackgroundCompletionHandler() -> (() -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        let handler = backgroundCompletionHandler
        backgroundCompletionHandler = nil
        return handler
    }

    private static func fingerprint(settings: AppSettings) -> String {
        "\(settings.proxyEnabled)-\(settings.proxyHost)-\(settings.proxyPort)-\(settings.proxyType)-\(settings.wifiOnly)-\(settings.maxConnections)"
    }
}

enum DownloadEngine {
    static func sessionConfiguration(settings: AppSettings) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 0
        config.waitsForConnectivity = true
        config.allowsCellularAccess = !settings.wifiOnly
        applyProxy(to: config, settings: settings)
        return config
    }

    /// Konfigurasi sesi background bersama: semua pengaturan sesi
    /// foreground dipertahankan, ditambah kunci yang membuat daemon
    /// sistem meneruskan unduhan walau app di-background/dibunuh.
    static func backgroundSessionConfiguration(settings: AppSettings) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.background(withIdentifier: BackgroundDownloadSession.identifier)
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 0
        config.waitsForConnectivity = true
        config.allowsCellularAccess = !settings.wifiOnly
        // Tugas yang dipicu pengguna harus langsung jalan, bukan
        // ditunda sistem sampai kondisi "ideal" (discretionary).
        config.isDiscretionary = false
        // Bangunkan app saat event sesi tiba (progres, selesai).
        config.sessionSendsLaunchEvents = true
        // Satu sesi bersama untuk semua segmen: batas koneksi per
        // host harus setinggi slider koneksi, seperti dulu satu sesi
        // per segmen yang tidak pernah kena batas ini.
        config.httpMaximumConnectionsPerHost = max(1, min(60, settings.maxConnections))
        applyProxy(to: config, settings: settings)
        return config
    }

    private static func applyProxy(to config: URLSessionConfiguration, settings: AppSettings) {
        if settings.proxyEnabled, !settings.proxyHost.isEmpty {
            var proxy: [AnyHashable: Any] = [:]
            // kCFNetworkProxies* constants are macOS-only; use the raw CFNetwork
            // proxy-dictionary string keys, which work on iOS too.
            if settings.proxyType.uppercased() == "SOCKS" {
                proxy["SOCKSEnable"] = true
                proxy["SOCKSProxy"] = settings.proxyHost
                proxy["SOCKSPort"] = settings.proxyPort
            } else {
                proxy["HTTPEnable"] = true
                proxy["HTTPProxy"] = settings.proxyHost
                proxy["HTTPPort"] = settings.proxyPort
                proxy["HTTPSEnable"] = true
                proxy["HTTPSProxy"] = settings.proxyHost
                proxy["HTTPSPort"] = settings.proxyPort
            }
            config.connectionProxyDictionary = proxy
        }
    }

    static func makeRequest(url: URL, settings: AppSettings, referer: String?, range: ClosedRange<Int64>?) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue(settings.userAgent, forHTTPHeaderField: "User-Agent")
        if let referer, !referer.isEmpty { req.setValue(referer, forHTTPHeaderField: "Referer") }
        if let range { req.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range") }
        return req
    }

    static func probe(url: URL, settings: AppSettings, referer: String?) async throws -> ProbeResult {
        // Try a 1-byte range probe first: it reveals total size + resume support without downloading.
        var req = makeRequest(url: url, settings: settings, referer: referer, range: 0...0)
        req.httpMethod = "GET"
        let config = sessionConfiguration(settings: settings)
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            // Diagnostics only: the exact status + mime the CDN answered
            // with, so a phone test can be read honestly (status, bytes,
            // HTML-vs-binary) without guessing. No behavior change.
            MDMLog("[DL] PROBE status=\(code) mime=\((response as? HTTPURLResponse)?.mimeType ?? "-")")
            throw NSError(domain: "MDMDownload", code: code, userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(code)"])
        }
        var total: Int64?
        if let cr = http.value(forHTTPHeaderField: "Content-Range") {
            // "bytes 0-0/12345"
            if let slash = cr.lastIndex(of: "/") {
                total = Int64(cr[cr.index(after: slash)...])
            }
        }
        if total == nil, let cl = http.value(forHTTPHeaderField: "Content-Length"), http.statusCode == 200 {
            total = Int64(cl)
        }
        let accept = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased().contains("bytes") || http.statusCode == 206
        var fileName: String?
        if let cd = http.value(forHTTPHeaderField: "Content-Disposition"), let name = fileNameFromContentDisposition(cd) {
            fileName = name
        }
        // Diagnostics only (see the failure branch above): a 200 with
        // an HTML body means the CDN refused with a page, not a file.
        // The 1-byte probe body is already in hand; sniffing its head
        // costs nothing and changes nothing about the download.
        let head = String(data: data.prefix(64), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        MDMLog("[DL] PROBE status=\(http.statusCode) mime=\(http.mimeType ?? "-") total=\(total.map(String.init) ?? "-") acceptRanges=\(accept) htmlBody=\(head.hasPrefix("<"))")
        return ProbeResult(totalBytes: total, acceptRanges: accept, fileName: fileName, mimeType: http.mimeType, finalURL: http.url ?? url)
    }

    static func fileNameFromContentDisposition(_ cd: String) -> String? {
        // filename*=UTF-8''... atau filename="...". Nilai dipotong di
        // ";" pertama: header bisa membawa parameter lanjutan
        // ("...; filename=...") yang bukan bagian dari nama — itu
        // yang membuat lock screen menampilkan
        // "model-Q5_K_M.gguf; filename...".
        if let range = cd.range(of: "filename*=") {
            let rest = String(cd[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            let parts = rest.components(separatedBy: "''")
            let raw = parts.count == 2 ? parts[1] : rest
            let cut = raw.split(separator: ";", maxSplits: 1).first.map(String.init) ?? raw
            let name = (cut.removingPercentEncoding ?? cut).trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : name
        }
        if let range = cd.range(of: "filename=") {
            var rest = String(cd[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("\"") {
                rest = String(rest.dropFirst())
                if let end = rest.firstIndex(of: "\"") { rest = String(rest[..<end]) }
            } else if let semi = rest.firstIndex(of: ";") {
                rest = String(rest[..<semi])
            }
            let name = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : name
        }
        return nil
    }

    /// Streams one byte-range into `destination` (appending) over the
    /// shared background session. Returns bytes written by THIS call.
    /// Pause/cancel membatalkan task-nya langsung (bukan sesinya,
    /// karena sesi dipakai bersama): `withTaskCancellationHandler`
    /// memanggil `task.cancel()`, delegate menyelesaikan
    /// continuation dengan NSURLErrorCancelled, dan retry tidak
    /// pernah mengulang pembatalan.
    static func downloadRange(url: URL, range: ClosedRange<Int64>?, destination: URL, settings: AppSettings, referer: String?, limiter: SpeedLimiter?, onBytes: ((Int64) -> Void)?) async throws -> Int64 {
        try Task.checkCancellation()
        if !FileManager.default.fileExists(atPath: destination.path) {
            FileManager.default.createFile(atPath: destination.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: destination)
        let session = BackgroundDownloadSession.session(settings: settings)
        let req = makeRequest(url: url, settings: settings, referer: referer, range: range)
        let task = session.dataTask(with: req)
        // Kunci tugas untuk log/adopsi: tugas tanpa record (yatim
        // dari peluncuran sebelumnya) dibatalkan delegate saat
        // callback-nya tiba.
        task.taskDescription = "mdm:\(destination.lastPathComponent)"
        let record = BackgroundDownloadDelegate.Record(fileHandle: handle, onBytes: onBytes, limiter: limiter)
        BackgroundDownloadDelegate.shared.attach(taskIdentifier: task.taskIdentifier, record: record)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int64, Error>) in
                BackgroundDownloadDelegate.shared.installContinuation(cont, for: task.taskIdentifier)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    static func verifyChecksum(file: URL, type: String, expected: String) throws -> Bool {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let computed: String
        switch type.uppercased() {
        case "SHA256":
            computed = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        case "SHA1":
            computed = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
        case "MD5":
            computed = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        default:
            return false
        }
        return computed.lowercased() == expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func sha256Hex(of file: URL) throws -> String {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
