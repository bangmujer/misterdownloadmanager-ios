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
/// tanpa record (tugas yatim — app dibunuh lalu dibangunkan di
/// background) TIDAK dibatalkan: hasilnya ditempel lewat
/// taskDescription, supaya unduhan latar belakang tetap jalan.
/// Byte yang sudah tertulis di file segmen/.part tetap utuh dan
/// dipakai lagi saat resume, yang menghitung ulang dari ukuran
/// file di disk.
///
/// WAJIB download task, bukan data task: sesi background HANYA
/// mendukung download/upload task. Data task di sesi background
/// diputus daemon sistem (NSURLErrorBackgroundSessionWasDisconnected
/// -997, "Koneksi ke layanan transfer latar belakang hilang") dan
/// itu membunuh semua segmen v1.0.18–1.0.20 begitu app
/// di-background — persis isi log perangkat 1 Des 2026.
final class BackgroundDownloadDelegate: NSObject, URLSessionDownloadDelegate {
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
        /// Total byte yang dilaporkan `didWriteData` sejauh ini;
        /// dipakai menghitung delta per callback.
        var lastTotalWritten: Int64 = 0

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

    /// Apakah task ini punya pemilik di proses ini. Dipakai
    /// rekonsiliasi sesi: tugas tanpa record adalah yatim dari
    /// peluncuran sebelumnya.
    func hasRecord(taskIdentifier: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return records[taskIdentifier] != nil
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
        // Catat byte yang benar-benar menempel, supaya log [DL] END
        // dan pembaca lain tidak selalu melihat 0.
        record.bytesWritten = bytes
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

    // Download task: daemon menulis ke file temp, lalu file temp
    // disalin (streaming) ke file segmen di didFinishDownloadingTo.
    // Progres/limiter dilaporkan dari didWriteData; byte yang
    // benar-benar menempel dihitung dari hasil salinan, bukan dari
    // sini — kalau task gagal, tidak ada byte yang menempel dan
    // retry meminta ulang Range dari ukuran file di disk.

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        lock.lock()
        let record = records[downloadTask.taskIdentifier]
        lock.unlock()
        guard let record else {
            // Tugas yatim (proses baru tanpa record, mis. app
            // dibangunkan di background): JANGAN dibatalkan —
            // biarkan jalan, hasilnya ditempel di
            // didFinishDownloadingTo lewat taskDescription.
            return
        }
        var delta: Int64 = 0
        lock.lock()
        delta = totalBytesWritten - record.lastTotalWritten
        record.lastTotalWritten = totalBytesWritten
        lock.unlock()
        guard delta > 0 else { return }
        record.limiter?.throttle(bytes: Int(delta))
        record.onBytes?(delta)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.lock()
        let record = records[downloadTask.taskIdentifier]
        lock.unlock()
        guard let record else {
            adoptOrphanDownload(downloadTask: downloadTask, location: location)
            return
        }
        // Respons non-2xx (mis. signed URL kedaluwarsa -> 403):
        // jangan tempel apa pun; catat error HTTP-nya supaya
        // didCompleteWithError memenangkannya atas error task
        // (-999) seperti sebelumnya.
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            MJRLog("[DL] SEGMENT status=\(http.statusCode) mime=\(http.mimeType ?? "-")")
            let responseError = NSError(domain: "MJRDownload", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(http.statusCode)"])
            try? record.fileHandle.close()
            finishRecord(record, taskIdentifier: downloadTask.taskIdentifier, error: responseError, bytes: 0)
            return
        }
        // Salin file temp ke file segmen (append), streaming 1 MB
        // per baca supaya RAM tidak menampung satu segmen utuh.
        var copied: Int64 = 0
        var copyError: Error?
        record.writeLock.lock()
        do {
            let source = try FileHandle(forReadingFrom: location)
            defer { try? source.close() }
            try record.fileHandle.seekToEnd()
            while let chunk = try source.read(upToCount: 1 << 20), !chunk.isEmpty {
                try record.fileHandle.write(contentsOf: chunk)
                copied += Int64(chunk.count)
            }
        } catch {
            copyError = error
        }
        record.writeLock.unlock()
        try? record.fileHandle.close()
        if let copyError {
            finishRecord(record, taskIdentifier: downloadTask.taskIdentifier, error: copyError, bytes: copied)
        } else {
            finishRecord(record, taskIdentifier: downloadTask.taskIdentifier, error: nil, bytes: copied)
        }
    }

    /// Salinan temp untuk tugas yatim: kunci statis supaya dua
    /// salinan ke file yang sama tidak saling selip.
    private static let orphanCopyLock = NSLock()

    /// Tempel hasil tugas yatim (proses baru tanpa record — app
    /// dibunuh lalu dibangunkan sistem di background): tujuan
    /// dibaca dari taskDescription ("mjr:<namaFile>") yang ditulis
    /// downloadRange saat tugas dibuat. Tanpa ini, byte yang
    /// selesai di background terbuang dan progres tampak beku
    /// sampai app dibuka lagi (1 Des 2026). Respons non-2xx
    /// dibuang seperti jalur record biasa.
    private func adoptOrphanDownload(downloadTask: URLSessionDownloadTask, location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            MJRLog("[DL] orphan status=\(http.statusCode) dibuang")
            return
        }
        guard let desc = downloadTask.taskDescription, desc.hasPrefix("mjr:") else {
            MJRLog("[DL] orphan tanpa taskDescription, temp dibuang")
            return
        }
        let name = String(desc.dropFirst(4))
        guard !name.isEmpty, !name.contains("/") else {
            MJRLog("[DL] orphan taskDescription aneh, temp dibuang")
            return
        }
        let dest = name.hasSuffix(".part")
            ? DownloadStore.downloadsDirectory().appendingPathComponent(name)
            : DownloadStore.segmentsDirectory().appendingPathComponent(name)
        var copied: Int64 = 0
        var copyError: Error?
        BackgroundDownloadDelegate.orphanCopyLock.lock()
        do {
            let source = try FileHandle(forReadingFrom: location)
            defer { try? source.close() }
            if !FileManager.default.fileExists(atPath: dest.path) {
                FileManager.default.createFile(atPath: dest.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: dest)
            defer { try? handle.close() }
            try handle.seekToEnd()
            while let chunk = try source.read(upToCount: 1 << 20), !chunk.isEmpty {
                try handle.write(contentsOf: chunk)
                copied += Int64(chunk.count)
            }
        } catch {
            copyError = error
        }
        BackgroundDownloadDelegate.orphanCopyLock.unlock()
        if let copyError {
            MJRLog("[DL] orphan tempel gagal \(name): \(copyError.localizedDescription)")
        } else {
            MJRLog("[DL] orphan ditempel \(name) bytes=\(copied)")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let record = records[task.taskIdentifier]
        lock.unlock()
        guard let record else { return }
        try? record.fileHandle.close()
        // Error respons yang tercatat HARUS menang atas error task:
        // saat didFinishDownloadingTo menolak respons non-2xx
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
            MJRLog("[DL] END bytes=\(bytesWritten) error=\(responseError.localizedDescription)")
            finishRecord(record, taskIdentifier: task.taskIdentifier, error: responseError, bytes: bytesWritten)
        } else if let error {
            // Jeda pengguna membatalkan task (-999); dicatat sebagai
            // cancel, bukan kegagalan, supaya log tes perangkat jujur.
            if (error as NSError).code == NSURLErrorCancelled {
                MJRLog("[DL] END bytes=\(bytesWritten) cancelled")
            } else {
                MJRLog("[DL] END bytes=\(bytesWritten) error=\(error.localizedDescription)")
            }
            finishRecord(record, taskIdentifier: task.taskIdentifier, error: error, bytes: bytesWritten)
        } else {
            MJRLog("[DL] END bytes=\(bytesWritten) done")
            finishRecord(record, taskIdentifier: task.taskIdentifier, error: nil, bytes: bytesWritten)
        }
    }

    /// Semua event sesi background selesai diproses: serahkan
    /// kembali kontrol ke sistem lewat completion handler yang
    /// dititipkan AppDelegate.
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let handler = BackgroundDownloadSession.takeBackgroundCompletionHandler() {
            MJRLog("[DL] event sesi background selesai")
            handler()
        }
    }
}

/// Pemegang sesi background bersama + completion handler event-nya.
/// Sesi dibuat sekali per proses; dibuat ulang hanya kalau sidik
/// pengaturan (proxy/Wi-Fi/koneksi/mode) berubah DAN tidak ada task
/// aktif — perubahan pengaturan di tengah unduhan berlaku untuk
/// unduhan berikutnya, bukan yang sedang jalan.
enum BackgroundDownloadSession {
    static let identifier = "com.bangmujer.mjrbrowser.downloads"

    private static let lock = NSLock()
    private static var session: URLSession?
    private static var fingerprint: String?
    private static var backgroundCompletionHandler: (() -> Void)?

    /// App dibangunkan sistem di background untuk event sesi
    /// (AppDelegate). Dibaca sekali oleh rekonsiliasi ensureSession.
    private static var backgroundWakePending = false

    static func noteBackgroundWake() {
        lock.lock()
        defer { lock.unlock() }
        backgroundWakePending = true
    }

    private static func consumeBackgroundWake() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let pending = backgroundWakePending
        backgroundWakePending = false
        return pending
    }

    static func session(settings: AppSettings) -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        let fp = fingerprint(settings: settings)
        if let existing = session, fp == fingerprint {
            return existing
        }
        if session == nil || BackgroundDownloadDelegate.shared.activeCount == 0 {
            session?.invalidateAndCancel()
            // Selalu sesi background bersama: rekonsiliasi dan
            // orphan-cancel harus melihat tugas daemon apa pun
            // modenya. Mode Cepat tidak memakai sesi ini sama
            // sekali — tiap range membuat sesi foreground sendiri
            // di downloadRangeForeground.
            let config = DownloadEngine.backgroundSessionConfiguration(settings: settings)
            // Antrean delegate konkuren: callback segmen yang berbeda
            // boleh jalan bersamaan (ini yang membuat pola MJR Browser cepat);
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

    /// Sesi untuk peluncuran ini, yang tugasnya masih tercatat.
    /// Dipakai rekonsiliasi: hanya sesi yang baru dibuat yang
    /// direkonsiliasi, sekali.
    private static var reconciledSession: URLSession?

    /// Buat sesi SEGERA saat app diluncurkan (termasuk saat sistem
    /// membangunkan app di background untuk event sesi), supaya
    /// daemon menyambungkan kembali tugas-tugas lama ke delegate
    /// proses ini SEBELUM ada tugas baru dibuat. Tanpa ini, sesi
    /// baru dibuat malas saat tombol lanjut ditekan — dan tugas
    /// baru di atas sesi yang terputus itu gagal -997 massal
    /// ("Tidak dapat berkomunikasi dengan layanan transfer latar
    /// belakang", log perangkat 1 Des 2026: resume setelah kill).
    /// Memanggilnya berulang aman: sesi yang sudah ada dipakai
    /// lagi, dan rekonsiliasi hanya jalan sekali per sesi baru.
    static func ensureSession(settings: AppSettings) {
        let created = session(settings: settings)
        lock.lock()
        let needsReconcile = reconciledSession !== created
        if needsReconcile { reconciledSession = created }
        lock.unlock()
        guard needsReconcile else { return }
        let wokeInBackground = consumeBackgroundWake()
        created.getAllTasks { tasks in
            // Bangun-background: tugas yatim DIBIARKAN jalan,
            // hasilnya ditempel lewat taskDescription saat selesai.
            // Membatalkannya di sini mematikan unduhan latar
            // belakang: progres tampak beku sampai app dibuka lagi
            // (1 Des 2026). Di foreground, tugas yatim dibatalkan
            // supaya percobaan Swift yang baru mengambil alih
            // segmennya tanpa dua penulis ke satu file.
            var cancelled = 0
            var leftRunning = 0
            for task in tasks where !BackgroundDownloadDelegate.shared.hasRecord(taskIdentifier: task.taskIdentifier) {
                if wokeInBackground {
                    leftRunning += 1
                } else {
                    task.cancel()
                    cancelled += 1
                }
            }
            if cancelled > 0 {
                MJRLog("[DL] tugas yatim dari peluncuran sebelumnya dibatalkan: \(cancelled) (byte di disk utuh, dipakai resume)")
            }
            if leftRunning > 0 {
                MJRLog("[DL] tugas yatim dibiarkan jalan di background: \(leftRunning)")
            }
        }
    }

    /// Batalkan tugas daemon tanpa record yang menarget file-file
    /// ini (segmen/.part satu item). Dipakai awal percobaan supaya
    /// tugas yatim dari bangun-background tidak menulis bersamaan
    /// dengan tugas baru ke file yang sama. Tugas ber-record (milik
    /// percobaan yang sedang jalan) tidak disentuh.
    static func cancelOrphanTasks(in session: URLSession, fileNames: Set<String>, completion: @escaping () -> Void) {
        session.getAllTasks { tasks in
            var cancelled = 0
            for task in tasks where !BackgroundDownloadDelegate.shared.hasRecord(taskIdentifier: task.taskIdentifier) {
                guard let desc = task.taskDescription, desc.hasPrefix("mjr:") else { continue }
                if fileNames.contains(String(desc.dropFirst(4))) {
                    task.cancel()
                    cancelled += 1
                }
            }
            if cancelled > 0 {
                MJRLog("[DL] tugas yatim item ini dibatalkan sebelum percobaan baru: \(cancelled)")
            }
            completion()
        }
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

/// Delegate pola lama (pra-1.0.18, dipulihkan di 1.0.37): satu sesi
/// foreground + satu delegate per panggilan downloadRange, memakai
/// DATA task yang menulis langsung ke file handle begitu data tiba.
/// Pola inilah yang membuat unduhan MJR Browser cepat (5-7 MB/s, 60
/// koneksi); sesi background bersama (1.0.18+) memelankan throughput
/// lewat daemon sistem — Mode Cepat sesi-bersama (1.0.35) hanya
/// mencapai 500 KB/s di perangkat, Mode Latar 229 KB/s.
/// Dipakai Mode Cepat; Mode Latar tetap memakai sesi background
/// bersama lewat BackgroundDownloadDelegate.
final class RangeDownloadDelegate: NSObject, URLSessionDataDelegate {
    private let fileHandle: FileHandle
    private let onBytes: ((Int64) -> Void)?
    private let limiter: SpeedLimiter?
    private var continuation: CheckedContinuation<Int64, Error>?
    private var task: URLSessionDataTask?
    private(set) var bytesWritten: Int64 = 0
    private var responseError: Error?

    init(fileHandle: FileHandle, onBytes: ((Int64) -> Void)?, limiter: SpeedLimiter?) {
        self.fileHandle = fileHandle
        self.onBytes = onBytes
        self.limiter = limiter
    }

    func run(session: URLSession, request: URLRequest) async throws -> Int64 {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int64, Error>) in
                self.continuation = cont
                let task = session.dataTask(with: request)
                self.task = task
                // Pembatalan yang tiba sebelum task sempat dibuat:
                // Task sudah cancelled, batalkan langsung.
                if Task.isCancelled { task.cancel() }
                task.resume()
            }
        } onCancel: { [weak self] in
            self?.task?.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            MJRLog("[DL] SEGMENT status=\(code) mime=\((response as? HTTPURLResponse)?.mimeType ?? "-")")
            responseError = NSError(domain: "MJRDownload", code: code, userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(code)"])
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try fileHandle.seekToEnd()
            try fileHandle.write(contentsOf: data)
        } catch {
            responseError = error
            dataTask.cancel()
            return
        }
        bytesWritten += Int64(data.count)
        limiter?.throttle(bytes: data.count)
        onBytes?(Int64(data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? fileHandle.close()
        // Error respons yang terekam HARUS menang atas error task:
        // saat didReceive membatalkan task karena respons non-2xx
        // (mis. URL bertanda tangan kedaluwarsa -> HTTP 403), error
        // task-nya hanya NSURLErrorCancelled (-999) yang dibaca
        // pemanggil sebagai "jeda pengguna" dan ditolak retry.
        // Memunculkan error HTTP yang sebenarnya mengubah jeda
        // palsu yang sunyi itu menjadi kegagalan yang terlihat
        // dengan penyebab yang benar.
        if let responseError {
            MJRLog("[DL] END bytes=\(bytesWritten) error=\(responseError.localizedDescription)")
            continuation?.resume(throwing: responseError)
        } else if let err = error {
            // Pembatalan pengguna (-999) dicatat sebagai cancel,
            // bukan kegagalan, supaya log perangkat terbaca jujur.
            if (err as NSError).code == NSURLErrorCancelled {
                MJRLog("[DL] END bytes=\(bytesWritten) cancelled")
            } else {
                MJRLog("[DL] END bytes=\(bytesWritten) error=\(err.localizedDescription)")
            }
            continuation?.resume(throwing: err)
        } else {
            MJRLog("[DL] END bytes=\(bytesWritten) done")
            continuation?.resume(returning: bytesWritten)
        }
        continuation = nil
    }
}

enum DownloadEngine {
    static func sessionConfiguration(settings: AppSettings) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 0
        config.waitsForConnectivity = true
        config.allowsCellularAccess = !settings.wifiOnly
        // Satu sesi bersama untuk semua segmen (Mode Cepat): batas
        // koneksi per host harus setinggi slider, seperti pada sesi
        // background — default sistem (6) akan mencekik 60 segmen.
        config.httpMaximumConnectionsPerHost = max(1, min(60, settings.maxConnections))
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
            MJRLog("[DL] PROBE status=\(code) mime=\((response as? HTTPURLResponse)?.mimeType ?? "-")")
            throw NSError(domain: "MJRDownload", code: code, userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(code)"])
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
        MJRLog("[DL] PROBE status=\(http.statusCode) mime=\(http.mimeType ?? "-") total=\(total.map(String.init) ?? "-") acceptRanges=\(accept) htmlBody=\(head.hasPrefix("<"))")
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

    /// Mengunduh satu byte-range ke `destination` (append).
    /// Mode Cepat: pola lama — sesi foreground + delegate baru per
    /// panggilan, DATA task menulis langsung ke file (cepat).
    /// Mode Latar: sesi background bersama, DOWNLOAD task (daemon
    /// menulis file temp, lalu disalin ke file segmen). Data task
    /// dilarang di sesi background: daemon memutusnya (-997).
    /// Mengembalikan byte yang ditempel ke file oleh panggilan ini.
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
        let landed: Int64
        if settings.useFastDownloadMode {
            landed = try await downloadRangeForeground(url: url, range: range, handle: handle, settings: settings, referer: referer, limiter: limiter, onBytes: onBytes)
        } else {
            landed = try await downloadRangeBackground(url: url, range: range, destination: destination, handle: handle, settings: settings, referer: referer, limiter: limiter, onBytes: onBytes)
        }
        // Tugas yang "selesai" tanpa satu byte pun menempel padahal
        // Range-nya tidak kosong (server/daemon menjawab body kosong)
        // harus dianggap gagal sementara, bukan segmen selesai: retry
        // meminta ulang Range dari ukuran disk. Tanpa ini, segmen 0
        // byte lolos sebagai sukses dan unduhan Failed di 100% (log
        // perangkat 1 Des 2026: END bytes=0 done berulang, segmen
        // 0/93224 byte). Range nil (unduh utuh) tidak kena aturan
        // ini: file kosong yang sah tetap ditangani size guard.
        if range != nil && landed == 0 {
            throw NSError(domain: "MJRDownload", code: -2, userInfo: [NSLocalizedDescriptionKey: "Server menjawab 0 byte untuk rentang yang diminta; mencoba lagi."])
        }
        return landed
    }

    /// Pola lama (pra-1.0.18, dipulihkan 1.0.37): sesi foreground
    /// baru + delegate baru per panggilan, DATA task menulis
    /// langsung ke file handle. `finishTasksAndInvalidate`
    /// membubarkan sesi setelah task selesai.
    private static func downloadRangeForeground(url: URL, range: ClosedRange<Int64>?, handle: FileHandle, settings: AppSettings, referer: String?, limiter: SpeedLimiter?, onBytes: ((Int64) -> Void)?) async throws -> Int64 {
        let delegate = RangeDownloadDelegate(fileHandle: handle, onBytes: onBytes, limiter: limiter)
        let config = sessionConfiguration(settings: settings)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: OperationQueue())
        defer { session.finishTasksAndInvalidate() }
        let req = makeRequest(url: url, settings: settings, referer: referer, range: range)
        return try await delegate.run(session: session, request: req)
    }

    /// Jalur sesi background bersama (1.0.18+): DOWNLOAD task di
    /// daemon, hasil ditempel dari file temp. Dipakai Mode Latar.
    /// Pause/cancel membatalkan task-nya langsung (bukan sesinya,
    /// karena sesi dipakai bersama): `withTaskCancellationHandler`
    /// memanggil `task.cancel()`, delegate menyelesaikan
    /// continuation dengan NSURLErrorCancelled, dan retry tidak
    /// pernah mengulang pembatalan.
    private static func downloadRangeBackground(url: URL, range: ClosedRange<Int64>?, destination: URL, handle: FileHandle, settings: AppSettings, referer: String?, limiter: SpeedLimiter?, onBytes: ((Int64) -> Void)?) async throws -> Int64 {
        let session = BackgroundDownloadSession.session(settings: settings)
        let req = makeRequest(url: url, settings: settings, referer: referer, range: range)
        let task = session.downloadTask(with: req)
        // Kunci tugas untuk log/adopsi: tugas tanpa record (yatim
        // dari peluncuran sebelumnya) dibatalkan delegate saat
        // callback-nya tiba.
        task.taskDescription = "mjr:\(destination.lastPathComponent)"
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
