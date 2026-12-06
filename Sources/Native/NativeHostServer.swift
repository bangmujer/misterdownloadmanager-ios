import AppKit
import Darwin
import Foundation

// Server soket Unix untuk host native messaging (mjr-native-host).
// Host (proses terpisah, dijalankan Chromium) terhubung ke soket ini,
// mengirim satu JSON per koneksi, dan menerima satu JSON balasan.
// Protokol permintaan: {"type": "ping" | "download" | "recent" |
// "downloadAct" | "open" | "openOptions", ...}.
enum NativeHostServer {
    private static var started = false

    static func start() {
        guard !started else { return }
        started = true
        let path = NativeSocketIO.socketPath
        let folder = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // Hapus soket basi dari jalan sebelumnya (bind gagal kalau file ada).
        try? FileManager.default.removeItem(atPath: path)
        Task.detached(priority: .background) {
            runLoop(path: path)
        }
    }

    private static func runLoop(path: String) {
        let fd = NativeSocketIO.listenUnixSocket(path: path)
        guard fd >= 0 else { return }
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { continue }
            Task.detached {
                await handleConnection(client)
            }
        }
    }

    private static func handleConnection(_ fd: Int32) async {
        defer { close(fd) }
        guard let line = NativeSocketIO.readLine(fd: fd) else { return }
        guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return
        }
        let reply = await dispatch(request)
        guard let data = try? JSONSerialization.data(withJSONObject: reply) else { return }
        NativeSocketIO.writeAll(fd: fd, data: data + Data([0x0A]))
    }

    private static func dispatch(_ request: [String: Any]) async -> [String: Any] {
        switch request["type"] as? String {
        case "ping":
            return ["ok": true, "version": "1.2.0"]
        case "download":
            guard let url = request["url"] as? String, !url.isEmpty else {
                return ["ok": false, "why": "no-url"]
            }
            let id = NativeDownloadIntake.shared.addDownload(
                url: url,
                filename: request["filename"] as? String,
                referrer: request["referrer"] as? String,
                cookies: request["cookies"] as? String,
                post: request["post"] as? String,
                postType: request["postType"] as? String,
                title: request["title"] as? String)
            return ["ok": true, "id": id]
        case "recent":
            let filter = request["filter"] as? String ?? "all"
            let search = request["search"] as? String ?? ""
            let limit = request["limit"] as? Int ?? 50
            return ["ok": true, "recent": NativeDownloadIntake.shared.recent(filter: filter, search: search, limit: limit)]
        case "downloadAct":
            let act = request["act"] as? String ?? ""
            let id = request["id"] as? Int ?? 0
            let done = NativeDownloadIntake.shared.act(act, id: id)
            return ["ok": done, "act": ["done": done]]
        case "open", "openOptions":
            await MainActor.run {
                NSApp.activate(ignoringOtherApps: true)
            }
            return ["ok": true]
        default:
            return ["ok": false, "why": "unknown-type"]
        }
    }
}
