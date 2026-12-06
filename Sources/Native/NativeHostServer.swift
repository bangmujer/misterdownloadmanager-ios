import AppKit
import Darwin
import Foundation

// Server soket Unix untuk host native messaging (mjr-native-host).
// Host (proses terpisah, dijalankan Chromium) terhubung ke soket ini,
// mengirim satu JSON per koneksi, dan menerima satu JSON balasan.
// Protokol permintaan: {"type": "ping" | "download" | "recent" |
// "downloadAct" | "open" | "openOptions", ...}.
enum NativeHostServer {
    // Ditulis sekali saat launch (dari init app, MainActor); dibaca hanya di start().
    nonisolated(unsafe) private static var started = false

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
        case "rules":
            return NativeRulesStore.shared.dictionary()
        case "site":
            let action = request["action"] as? String ?? ""
            let host = request["host"] as? String ?? ""
            let done: Bool
            switch action {
            case "showSite", "includeSite":
                done = NativeRulesStore.shared.setSiteExcluded(host, excluded: false)
            case "hideSite", "excludeSite":
                done = NativeRulesStore.shared.setSiteExcluded(host, excluded: true)
            default:
                done = false
            }
            return ["ok": done]
        case "panel":
            // Tombol video tampil kecuali situsnya dikecualikan.
            let page = request["url"] as? String ?? ""
            let host = URL(string: page)?.host ?? ""
            if !host.isEmpty && NativeRulesStore.shared.isExcluded(host) {
                return ["ok": false, "why": "excluded"]
            }
            return ["ok": true, "compact": true]
        case "videoLookup":
            guard let video = request["videoLookup"] as? [String: Any] else {
                return ["ok": false, "why": "no-video"]
            }
            let lookup = await NativeVideoLookup.resolve(
                page: video["page"] as? String ?? "",
                src: video["src"] as? String,
                title: video["title"] as? String,
                referrer: video["referrer"] as? String,
                cookies: request["cookies"] as? String)
            return ["lookup": NativeVideoLookup.dictionary(lookup)]
        case "videoPoll":
            guard let poll = request["videoPoll"] as? [String: Any],
                  let token = poll["token"] as? String,
                  let lookup = NativeVideoLookup.lookup(token: token) else {
                return ["lookup": ["state": "gone"]]
            }
            return ["lookup": NativeVideoLookup.dictionary(lookup)]
        case "videoPick":
            guard let pick = request["videoPick"] as? [String: Any],
                  let token = pick["token"] as? String,
                  let choice = pick["choice"] as? Int,
                  let lookup = NativeVideoLookup.pick(token: token, choice: choice) else {
                return ["fallback": true]
            }
            return ["lookup": NativeVideoLookup.dictionary(lookup)]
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
