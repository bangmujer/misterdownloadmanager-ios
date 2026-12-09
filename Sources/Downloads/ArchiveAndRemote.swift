import Foundation
import ZIPFoundation
import Network
import UniformTypeIdentifiers

/// Archive extraction: ZIP via ZIPFoundation (stored + deflate). 7z/RAR need
/// the external 7-Zip program on desktop; on iOS there is no such helper, so
/// those formats report as unsupported instead of pretending to extract.
enum ArchiveExtractor {
    static func isSupportedArchive(_ fileName: String) -> Bool {
        ["zip"].contains((fileName as NSString).pathExtension.lowercased())
    }
    static func extract(zipURL: URL, to destinationDir: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        let archive = try Archive(url: zipURL, accessMode: .read)
        // S3: no entry may escape the destination. Entries are resolved
        // against the destination and skipped when the resolved path
        // leaves it (absolute paths, `..` segments); symlinks and other
        // non-file entries are skipped outright.
        // Caps (audit v1.2.46 downloads m6): at most 5.000 entries and
        // 500 MB extracted in total, measured on disk as files land;
        // on failure the partial extraction is removed again.
        let basePath = destinationDir.standardized.path
        var extracted: [URL] = []
        var totalBytes: UInt64 = 0
        do {
            for entry in archive {
                guard extracted.count < 5_000 else {
                    throw NSError(domain: "MJRArchive", code: 0, userInfo: [NSLocalizedDescriptionKey: "Arsip ZIP melebihi batas 5.000 entri."])
                }
                guard entry.type == .file || entry.type == .directory else { continue }
                let dest = destinationDir.appendingPathComponent(entry.path).standardized
                guard dest.path == basePath || dest.path.hasPrefix(basePath + "/") else { continue }
                if entry.type == .directory {
                    try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
                } else {
                    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    _ = try archive.extract(entry, to: dest)
                    totalBytes += (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.uint64Value ?? 0
                    guard totalBytes <= 500_000_000 else {
                        throw NSError(domain: "MJRArchive", code: 0, userInfo: [NSLocalizedDescriptionKey: "Arsip ZIP melebihi batas total ekstraksi 500 MB."])
                    }
                    extracted.append(dest)
                }
            }
        } catch {
            for url in extracted { try? FileManager.default.removeItem(at: url) }
            throw error
        }
        return extracted
    }
}

extension String {
    /// S2: escape for interpolation into the remote control page's HTML.
    var mjrHTMLEscaped: String {
        var out = self
        out = out.replacingOccurrences(of: "&", with: "&amp;")
        out = out.replacingOccurrences(of: "<", with: "&lt;")
        out = out.replacingOccurrences(of: ">", with: "&gt;")
        out = out.replacingOccurrences(of: "\"", with: "&quot;")
        out = out.replacingOccurrences(of: "'", with: "&#39;")
        return out
    }

    /// Escape for interpolation into a single-quoted JavaScript string
    /// literal inside a DOUBLE-QUOTED HTML attribute (onclick) in the
    /// remote pages (file names can contain quotes). Two layers, in
    /// this order: JS-string escapes first, then HTML-attribute
    /// escapes — a `"` in a file name used to close the attribute and
    /// inject arbitrary attributes/JS (stored XSS, audit v1.2.46
    /// M4: the pairing token sits in the same DOM). The browser
    /// decodes the entities back before JS parses the string, so the
    /// JS value is unchanged for benign names.
    var mjrJSEscaped: String {
        var out = self
        out = out.replacingOccurrences(of: "\\", with: "\\\\")
        out = out.replacingOccurrences(of: "'", with: "\\'")
        out = out.replacingOccurrences(of: "\r", with: "")
        out = out.replacingOccurrences(of: "\n", with: "")
        out = out.replacingOccurrences(of: "&", with: "&amp;")
        out = out.replacingOccurrences(of: "\"", with: "&quot;")
        out = out.replacingOccurrences(of: "<", with: "&lt;")
        out = out.replacingOccurrences(of: ">", with: "&gt;")
        return out
    }
}

/// Minimal LAN remote control, mirroring the upstream remote-control idea: while the app
/// is in the foreground, a paired phone/browser on the same Wi-Fi can list
/// downloads and add/pause/resume them over plain HTTP on the chosen port.
/// S1: every request must carry the pairing token — as a `?token=` query
/// item or an `Authorization: Bearer` header — or it gets a 401. The token
/// lives in the Keychain, is shown in Settings → Remote control, and is
/// baked into the address shown there, so first use needs no typing.
///
/// File sharing rides on the same listener and the same token: `GET /files`
/// lists the Downloads folder and `GET /files/<name>` streams the file down,
/// so a PC or another phone on the same Wi-Fi can fetch downloads by
/// scanning the QR code in the sharing sheet. The listing page is
/// read-write like My Files: `POST /files/delete` removes a file or
/// folder (token + path guards, JS confirm in the page, backed up
/// first when automatic backups are on).
final class RemoteServer {
    private var listener: NWListener?
    private weak var store: DownloadStore?
    /// Downloads folder captured at start (off-main-thread reads must not
    /// touch the store's @Published state).
    private var shareBaseDir: URL?

    /// @MainActor: DownloadStore is main-actor-isolated, so reading
    /// `store.downloadsDir` here needs this context (run #172 failed
    /// without it: "main actor-isolated property 'downloadsDir' can not
    /// be referenced from a nonisolated context"). Call sites are
    /// MJRApp onAppear/onChange — already on the main actor.
    @MainActor
    func start(store: DownloadStore, port: UInt16) {
        self.store = store
        shareBaseDir = store.downloadsDir
        _ = MJRSecrets.ensureRemoteToken()
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        } catch {
            Task { @MainActor in store.lastError = "Remote control gagal start: \(error.localizedDescription)" }
            return
        }
        listener?.stateUpdateHandler = { state in
            if case .ready = state {
                if let ip = Self.localIPAddress() {
                    let address = "http://\(ip):\(port)/?token=\(MJRSecrets.ensureRemoteToken())"
                    Task { @MainActor in store.remoteAddress = address }
                } else {
                    // No LAN address (phone not on Wi-Fi): leave the
                    // address unset so the sheet says so instead of
                    // showing a dead localhost/cellular URL.
                    Task { @MainActor in store.remoteAddress = nil }
                }
            }
        }
        listener?.newConnectionHandler = { [weak self] connection in
            self?.handle(connection: connection)
        }
        listener?.start(queue: .global(qos: .userInitiated))
    }

    func stop() {
        listener?.cancel(); listener = nil
        Task { @MainActor in self.store?.remoteAddress = nil }
    }

    private func handle(connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            defer { connection.cancel() }
            guard let self, let data, let request = String(data: data, encoding: .utf8) else { return }
            let lines = request.components(separatedBy: "\r\n")
            let firstLine = lines.first ?? ""
            let parts = firstLine.components(separatedBy: " ")
            let method = parts.first ?? "GET"
            let rawPath = parts.count > 1 ? parts[1] : "/"
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if line.isEmpty { break }
                let kv = line.split(separator: ":", maxSplits: 1)
                if kv.count == 2 {
                    headers[String(kv[0]).lowercased()] = kv[1].trimmingCharacters(in: .whitespaces)
                }
            }
            // Downloads stream only on GET: a POST to a /files/... path
            // must reach the responder (delete) instead of downloading.
            if method == "GET", self.serveFileDownloadIfNeeded(rawPath: rawPath, headers: headers, connection: connection) { return }
            let (status, body) = self.response(statusAndBodyFor: rawPath, headers: headers, method: method)
            let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in connection.cancel() })
            _ = isComplete; _ = error
        }
    }

    /// Token check shared by the HTML pages and the file-sharing routes:
    /// returns the token when the request carries it, nil otherwise.
    private func authorizedToken(rawPath: String, headers: [String: String]) -> String? {
        let token = MJRSecrets.ensureRemoteToken()
        let comps = URLComponents(string: "http://x\(rawPath)")
        let queryToken = comps?.queryItems?.first(where: { $0.name == "token" })?.value
        let headerToken = headers["authorization"].map { $0.replacingOccurrences(of: "Bearer ", with: "") }
        return (queryToken == token || headerToken == token) ? token : nil
    }

    private func response(statusAndBodyFor rawPath: String, headers: [String: String], method: String) -> (String, String) {
        // S1: the pairing token is read fresh on every request, so
        // regenerating it in Settings takes effect immediately.
        guard let token = authorizedToken(rawPath: rawPath, headers: headers) else {
            return ("401 Unauthorized", "<html><head><meta name='viewport' content='width=device-width'></head><body><h1>401 — token pairing dibutuhkan</h1><p>Buka alamat lengkap dari Pengaturan → Remote control di aplikasi, atau kirim header <code>Authorization: Bearer &lt;token&gt;</code>.</p></body></html>")
        }
        let comps = URLComponents(string: "http://x\(rawPath)")
        let path = comps?.path ?? rawPath
        guard let store = store else { return ("200 OK", "<h1>MJR Browser (iOS)</h1>") }
        // Actions are read synchronously from the store's published state on the
        // main actor via a quick hop; mutations go through Task so the HTTP
        // reply is never blocked on the UI thread.
        if path.hasPrefix("/add") {
            if let url = comps?.queryItems?.first(where: { $0.name == "url" })?.value {
                Task { @MainActor in _ = store.addItem(urlString: url) }
                return ("200 OK", "<h1>Added</h1><p>\(url.mjrHTMLEscaped)</p><a href='/?token=\(token.mjrHTMLEscaped)'>Back</a>")
            }
        }
        if path.hasPrefix("/pause/") {
            let idStr = String(path.dropFirst("/pause/".count))
            if let id = UUID(uuidString: idStr) { Task { @MainActor in store.pause(id: id) } }
        }
        if path.hasPrefix("/resume/") {
            let idStr = String(path.dropFirst("/resume/".count))
            if let id = UUID(uuidString: idStr) { Task { @MainActor in store.start(id: id) } }
        }
        if path == "/files/delete" {
            // Delete from the shared folder: POST only (this minimal
            // server reads no request body, so the target rides in the
            // query like the other actions), token already checked
            // above, and the listing page asks confirm() first. Same
            // backup-first rule as deleting in My Files (WQFiles).
            guard method == "POST" else {
                return ("405 Method Not Allowed", "<html><head><meta name='viewport' content='width=device-width'></head><body><h1>405 — hapus harus lewat POST</h1></body></html>")
            }
            guard let file = comps?.queryItems?.first(where: { $0.name == "file" })?.value, !file.isEmpty else {
                return ("400 Bad Request", "<html><head><meta name='viewport' content='width=device-width'></head><body><h1>400 — nama berkas tidak ada</h1></body></html>")
            }
            return deleteSharedFile(relativePath: file, token: token)
        }
        if path == "/files" || path.hasPrefix("/files/") {
            let rel = String(path.dropFirst("/files".count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return filesListingResponse(relativePath: rel, token: token)
        }
        // Snapshot read must happen on the main actor; the listener thread
        // cannot safely read @Published state, so render from a cached copy
        // refreshed by the store (see RemoteSnapshot below).
        let rows = RemoteSnapshot.shared.rows.map { row in
            "<li>\(row.name.mjrHTMLEscaped) — \(row.state.mjrHTMLEscaped) \(Int(row.progress * 100))% — <a href='/pause/\(row.id)?token=\(token.mjrHTMLEscaped)'>Pause</a> <a href='/resume/\(row.id)?token=\(token.mjrHTMLEscaped)'>Resume</a></li>"
        }.joined()
        return ("200 OK", "<html><head><meta name='viewport' content='width=device-width'></head><body><h1>MJR Browser (iOS)</h1><p>Remote control — token pairing aktif.</p><p><a href='/files?token=\(token.mjrHTMLEscaped)'>Berkas unduhan — berbagi via WiFi</a></p><form action='/add'><input type='hidden' name='token' value='\(token.mjrHTMLEscaped)'><input name='url' placeholder='https://…' size='40'><button>Add</button></form><ul>\(rows)</ul></body></html>")
    }

    /// `GET /files` listing (and 404 for paths outside the shared folder or
    /// that do not exist). File downloads themselves are intercepted in
    /// `handle` and streamed by `serveFileDownloadIfNeeded`.
    private func filesListingResponse(relativePath: String, token: String) -> (String, String) {
        let pageHead = "<html><head><meta name='viewport' content='width=device-width'><style>button{margin-left:8px}</style><script>function mjrDelete(rel,name){if(!confirm('Hapus '+JSON.stringify(name)+'? Salinannya dicadangkan dulu bila cadangan otomatis aktif.'))return;fetch('/files/delete?token=\(token.mjrHTMLEscaped)&file='+encodeURIComponent(rel),{method:'POST'}).then(function(r){if(r.ok){location.reload();}else{alert('Gagal menghapus ('+r.status+').');}}).catch(function(){alert('Gagal menghapus.');});}</script></head><body>"
        guard let base = shareBaseDir else {
            return ("200 OK", "\(pageHead)<h1>Berbagi berkas belum siap</h1></body></html>")
        }
        let basePath = base.standardized.resolvingSymlinksInPath().path
        let dir = base.appendingPathComponent(relativePath).standardized.resolvingSymlinksInPath()
        guard dir.path == basePath || dir.path.hasPrefix(basePath + "/") else {
            return ("404 Not Found", "\(pageHead)<h1>404 — di luar folder berbagi</h1></body></html>")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            return ("404 Not Found", "\(pageHead)<h1>404 — berkas tidak ditemukan</h1></body></html>")
        }
        let entries = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles])) ?? []
        let visible = entries.filter { !$0.lastPathComponent.hasSuffix(".part") }
        let sorted = visible.sorted {
            let aDir = (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let bDir = (try? $1.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if aDir != bDir { return aDir }
            return $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
        }
        let rows = sorted.map { entry -> String in
            let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let rel = relativePath.isEmpty ? entry.lastPathComponent : relativePath + "/" + entry.lastPathComponent
            let href = "/files/" + (rel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? rel) + "?token=\(token.mjrHTMLEscaped)"
            let name = entry.lastPathComponent.mjrHTMLEscaped
            let deleteButton = "<button onclick=\"mjrDelete('\(rel.mjrJSEscaped)','\(entry.lastPathComponent.mjrJSEscaped)')\">Hapus</button>"
            if isDirectory {
                return "<li>📁 <a href='\(href)'>\(name)/</a>\(deleteButton)</li>"
            }
            let size = (try? entry.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let sizeText = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            return "<li>📄 <a href='\(href)'>\(name)</a> (\(sizeText.mjrHTMLEscaped))\(deleteButton)</li>"
        }.joined()
        let parentLink: String
        if relativePath.isEmpty {
            parentLink = ""
        } else {
            let parent = (relativePath as NSString).deletingLastPathComponent
            let parentHref = parent.isEmpty ? "/files?token=\(token.mjrHTMLEscaped)" : "/files/\(parent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? parent)?token=\(token.mjrHTMLEscaped)"
            parentLink = "<p><a href='\(parentHref)'>← Kembali</a></p>"
        }
        let title = relativePath.isEmpty ? "Berkas unduhan" : "Berkas unduhan — \(relativePath.mjrHTMLEscaped)"
        return ("200 OK", "\(pageHead)<h1>\(title)</h1><p><a href='/?token=\(token.mjrHTMLEscaped)'>← Remote control</a></p>\(parentLink)<ul>\(rows)</ul><p>Unduhan langsung dari folder Unduhan di perangkat ini, selama aplikasi terbuka. Berkas bisa dihapus dari halaman ini — salinannya dicadangkan dulu bila cadangan otomatis aktif (File Saya → Cadangan & Baru dihapus).</p></body></html>")
    }

    /// Removes one file or folder from the shared Downloads folder.
    /// Path handling mirrors the listing/download routes: the target is
    /// standardized and symlink-resolved and must stay inside the shared
    /// folder, so `..` and symlinks out of it are refused. Backs up
    /// first exactly like My Files (a no-op when the automatic-backup
    /// switch is off), then removes.
    private func deleteSharedFile(relativePath: String, token: String) -> (String, String) {
        let pageHead = "<html><head><meta name='viewport' content='width=device-width'></head><body>"
        guard let base = shareBaseDir else {
            return ("503 Service Unavailable", "\(pageHead)<h1>503 — berbagi berkas belum siap</h1></body></html>")
        }
        let basePath = base.standardized.resolvingSymlinksInPath().path
        let target = base.appendingPathComponent(relativePath).standardized.resolvingSymlinksInPath()
        guard target.path != basePath, target.path.hasPrefix(basePath + "/") else {
            return ("404 Not Found", "\(pageHead)<h1>404 — di luar folder berbagi</h1></body></html>")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir) else {
            return ("404 Not Found", "\(pageHead)<h1>404 — berkas tidak ditemukan</h1></body></html>")
        }
        WQBackups.backup(target)
        do {
            try WQRemoval.remove(target)
        } catch {
            return ("500 Internal Server Error", "\(pageHead)<h1>500 — gagal menghapus</h1><p>\(error.localizedDescription.mjrHTMLEscaped)</p></body></html>")
        }
        let parent = (relativePath as NSString).deletingLastPathComponent
        let backHref = parent.isEmpty ? "/files?token=\(token.mjrHTMLEscaped)" : "/files/\(parent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? parent)?token=\(token.mjrHTMLEscaped)"
        return ("200 OK", "\(pageHead)<h1>Terhapus</h1><p>\(target.lastPathComponent.mjrHTMLEscaped) sudah dihapus.</p><p><a href='\(backHref)'>← Kembali ke daftar berkas</a></p></body></html>")
    }

    /// Streams one shared file in 64 KB chunks so a large download never
    /// sits whole in memory. Returns true only for a token-authorized
    /// request for a regular file inside the shared folder; anything else
    /// falls through to the HTML responder (which also produces the 401
    /// for a missing token). Sends complete synchronously — the receive
    /// closure's `defer { connection.cancel() }` fires only after the
    /// last chunk is acknowledged.
    private func serveFileDownloadIfNeeded(rawPath: String, headers: [String: String], connection: NWConnection) -> Bool {
        guard authorizedToken(rawPath: rawPath, headers: headers) != nil,
              let base = shareBaseDir else { return false }
        let comps = URLComponents(string: "http://x\(rawPath)")
        let path = comps?.path ?? rawPath
        guard path.hasPrefix("/files/") else { return false }
        let rel = String(path.dropFirst("/files/".count))
        guard !rel.isEmpty else { return false }
        let basePath = base.standardized.resolvingSymlinksInPath().path
        let target = base.appendingPathComponent(rel).standardized.resolvingSymlinksInPath()
        guard target.path == basePath || target.path.hasPrefix(basePath + "/") else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir), !isDir.boolValue else { return false }
        let size = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let mime = UTType(filenameExtension: target.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let safeName = target.lastPathComponent
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        let header = "HTTP/1.1 200 OK\r\nContent-Type: \(mime)\r\nContent-Disposition: attachment; filename=\"\(safeName)\"\r\nContent-Length: \(size)\r\nConnection: close\r\n\r\n"
        sendAndWait(connection: connection, data: Data(header.utf8))
        if let handle = try? FileHandle(forReadingFrom: target) {
            defer { try? handle.close() }
            while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
                sendAndWait(connection: connection, data: chunk)
            }
        }
        return true
    }

    private func sendAndWait(connection: NWConnection, data: Data) {
        let done = DispatchSemaphore(value: 0)
        connection.send(content: data, completion: .contentProcessed { _ in done.signal() })
        done.wait()
    }

    /// The LAN address other devices should open: the Wi-Fi
    /// interface (en0) first. The old version returned the FIRST up
    /// IPv4 interface in getifaddrs order, which on a phone off Wi-Fi
    /// is the cellular interface (pdp_ip0, a carrier CGNAT 10.x
    /// address) — the QR then showed a URL no device on the Wi-Fi
    /// could open. Cellular, VPN tunnels (utun*) and awdl0 are never
    /// LAN addresses; nil means "not on Wi-Fi" so the UI can say so
    /// instead of showing a dead URL.
    static func localIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & Int32(IFF_UP)) != 0, (flags & Int32(IFF_LOOPBACK)) == 0 else { continue }
            guard let ifaAddr = ptr.pointee.ifa_addr else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            let addr = ifaAddr.pointee
            guard addr.sa_family == UInt8(AF_INET) else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(ifaAddr, socklen_t(addr.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: hostname)
            guard !ip.hasPrefix("127.") else { continue }
            if name == "en0" { return ip }
            if fallback == nil, !name.hasPrefix("pdp_ip"), !name.hasPrefix("utun"), name != "awdl0" {
                fallback = ip
            }
        }
        return fallback
    }
}

/// Small locked snapshot so the background HTTP listener never touches
/// @Published state off the main thread.
final class RemoteSnapshot {
    static let shared = RemoteSnapshot()
    struct Row { var id: UUID; var name: String; var state: String; var progress: Double }
    private let lock = NSLock()
    private var _rows: [Row] = []
    var rows: [Row] { lock.lock(); defer { lock.unlock() }; return _rows }
    func refresh(from items: [DownloadItem]) {
        let newRows = items.map { Row(id: $0.id, name: $0.fileName, state: $0.state.label, progress: $0.progress) }
        lock.lock(); _rows = newRows; lock.unlock()
    }
}
