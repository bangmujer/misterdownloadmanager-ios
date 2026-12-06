import Darwin
import Foundation

// mjr-native-host: Chrome native messaging host untuk MJR Browser Native.
// Chromium (CEF di app native, Chrome/Brave di luar) menjalankan host ini
// sebagai proses terpisah dan berbicara lewat stdin/stdout dengan framing
// standar Chrome: 4 byte panjang (little-endian) + JSON UTF-8.
//
// Protokol yang dipakai = pesan-pesan ekstensi upstream Mister Download
// Manager (anefzaoui/misterdownloadmanager, extension/background.js).
// Host ini TIDAK mengunduh sendiri: ia meneruskan permintaan ke app lewat
// soket Unix, lalu membalas ekstensi dengan bentuk yang ekstensi kenali
// ({ok: true} / {ok: false, why}).
//
// Batasan v1 (jujur, dicatat di CHANGELOG): hanya serah-terima eksplisit
// (klik kanan / daftar media popup) — auto-capture (rules), tombol video
// (panel/lookup), dan daftar recent penuh mengikuti setelah intake
// di-upgrade ke DownloadEngine di slice 2. Tanpa app, unduhan tetap di
// browser (perilaku aman ekstensi upstream sendiri).
struct NativeHost {
    static let appVersion = "1.2.0"
    static let maxMessageBytes = 64 * 1024 * 1024

    func run() {
        while true {
            guard let lenData = NativeSocketIO.readExact(fd: STDIN_FILENO, count: 4) else {
                break // stdin ditutup — keluar
            }
            let length = lenData.withUnsafeBytes { UInt32(littleEndian: $0.load(as: UInt32.self)) }
            guard length <= Self.maxMessageBytes else { break }
            guard let payload = NativeSocketIO.readExact(fd: STDIN_FILENO, count: Int(length)) else {
                break
            }
            let reply = handle(payload)
            writeFramed(reply)
        }
    }

    private func writeFramed(_ payload: Data) {
        var len = UInt32(payload.count).littleEndian
        let header = Data(bytes: &len, count: 4)
        NativeSocketIO.writeAll(fd: STDOUT_FILENO, data: header)
        NativeSocketIO.writeAll(fd: STDOUT_FILENO, data: payload)
    }

    private func handle(_ payload: Data) -> Data {
        guard let message = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return encode(errorReply(why: "bad-message"))
        }
        let reply = dispatch(message)
        return encode(reply)
    }

    private func encode(_ dict: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{\"ok\":false,\"why\":\"encode\"}".utf8)
    }

    // Setiap balasan membawa versi app + videoLookup false, supaya cek versi
    // ekstensi (update-app) dan tombol video bekerja di balasan apa pun.
    private func withCommon(_ dict: [String: Any]) -> [String: Any] {
        var out = dict
        out["version"] = Self.appVersion
        out["videoLookup"] = false
        return out
    }

    private func errorReply(why: String) -> [String: Any] {
        withCommon(["ok": false, "why": why])
    }

    private func okReply(_ extra: [String: Any] = [:]) -> [String: Any] {
        var out: [String: Any] = ["ok": true]
        for (key, value) in extra { out[key] = value }
        return withCommon(out)
    }

    private func dispatch(_ message: [String: Any]) -> [String: Any] {
        // Unduh semua tautan: {links: [...], referrer, cookies, ...}
        if let links = message["links"] as? [String], !links.isEmpty {
            return handleLinks(message, links: links)
        }
        // Unduh satu file/video: video membawa `src` (stream) + `url` (halaman);
        // file biasa hanya `url`. Selalu unduh `src` kalau ada.
        if let target = (message["src"] as? String) ?? (message["url"] as? String),
           !target.isEmpty {
            return handleDownload(message, url: target)
        }
        // Daftar unduhan terbaru untuk popup.
        if let recent = message["recent"] as? [String: Any] {
            return handleRecent(recent)
        }
        // Tombol popup pada unduhan: pause / resume / remove.
        if let act = message["downloadAct"] as? [String: Any] {
            return handleDownloadAct(act)
        }
        // Aturan auto-capture: belum didukung v1 — ekstensi lalu membiarkan
        // browser menyimpan semuanya (aman, bukan error).
        if message["rules"] != nil {
            return errorReply(why: "refused")
        }
        // Tombol video di halaman: belum didukung v1.
        if message["panel"] != nil {
            return errorReply(why: "refused")
        }
        // Poll/pick video: tidak ada lookup di v1.
        if message["videoPoll"] != nil {
            return withCommon(["lookup": ["state": "gone"]])
        }
        if message["videoPick"] != nil {
            return errorReply(why: "refused")
        }
        // Buka app / pengaturan.
        if message["open"] != nil || message["openOptions"] != nil {
            let type = message["openOptions"] != nil ? "openOptions" : "open"
            return forwardToApp(["type": type])
        }
        // Pesan UI lain (tampilkan unduhan/situs, sembunyikan, kecualikan,
        // tolak tawaran): terima dan abaikan — tidak ada efek samping.
        if message["showDownload"] != nil || message["showSite"] != nil
            || message["hideSite"] != nil || message["excludeSite"] != nil
            || message["includeSite"] != nil || message["declined"] != nil {
            return okReply()
        }
        return errorReply(why: "refused")
    }

    private func handleDownload(_ message: [String: Any], url: String) -> [String: Any] {
        var request: [String: Any] = ["type": "download", "url": url]
        for key in ["filename", "referrer", "cookies", "post", "postType", "title"] {
            if let value = message[key] { request[key] = value }
        }
        return forwardToApp(request)
    }

    private func handleLinks(_ message: [String: Any], links: [String]) -> [String: Any] {
        var sent = 0
        var refused = 0
        var lastWhy: String?
        for link in links {
            var request: [String: Any] = ["type": "download", "url": link]
            for key in ["referrer", "cookies"] {
                if let value = message[key] { request[key] = value }
            }
            let reply = forwardToApp(request)
            if reply["ok"] as? Bool == true {
                sent += 1
            } else {
                refused += 1
                lastWhy = reply["why"] as? String
            }
        }
        if sent == 0 {
            return errorReply(why: lastWhy ?? "failed")
        }
        return okReply(["sent": sent, "refused": refused, "leftOut": 0])
    }

    private func handleRecent(_ recent: [String: Any]) -> [String: Any] {
        let request: [String: Any] = [
            "type": "recent",
            "filter": recent["filter"] as? String ?? "all",
            "search": recent["search"] as? String ?? "",
            "limit": recent["limit"] as? Int ?? 50,
        ]
        return forwardToApp(request)
    }

    private func handleDownloadAct(_ act: [String: Any]) -> [String: Any] {
        let request: [String: Any] = [
            "type": "downloadAct",
            "act": act["act"] as? String ?? "",
            "id": act["id"] as? Int ?? 0,
        ]
        let reply = forwardToApp(request)
        if reply["ok"] as? Bool == true {
            return okReply(["act": ["done": true]])
        }
        return errorReply(why: reply["why"] as? String ?? "failed")
    }

    // Kirim satu permintaan ke app lewat soket Unix. Kalau app belum jalan,
    // jalankan dulu lalu coba lagi sampai 10 detik (perilaku START_WAIT
    // upstream). Kalau tetap tidak terjangkau, balas not-running supaya
    // ekstensi membiarkan unduhan di browser.
    private func forwardToApp(_ request: [String: Any]) -> [String: Any] {
        if let reply = tryApp(request) { return reply }
        launchApp()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            if let reply = tryApp(request) { return reply }
        }
        return errorReply(why: "not-running")
    }

    private func tryApp(_ request: [String: Any]) -> [String: Any]? {
        let fd = NativeSocketIO.connectUnixSocket(path: NativeSocketIO.socketPath)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              NativeSocketIO.writeAll(fd: fd, data: data + Data([0x0A])) else {
            return nil
        }
        shutdown(fd, SHUT_WR)
        guard let line = NativeSocketIO.readLine(fd: fd, timeoutSeconds: 15) else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: line) as? [String: Any]) ?? nil
    }

    // Lokasi app dari lokasi biner host sendiri:
    // <App>.app/Contents/Helpers/mjr-native-host -> <App>.app
    private func appURL() -> URL? {
        var url = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        url = url.deletingLastPathComponent() // Helpers
        url = url.deletingLastPathComponent() // Contents
        url = url.deletingLastPathComponent() // *.app
        guard url.pathExtension == "app" else { return nil }
        return url
    }

    private func launchApp() {
        guard let app = appURL() else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [app.path]
        try? process.run()
    }
}
