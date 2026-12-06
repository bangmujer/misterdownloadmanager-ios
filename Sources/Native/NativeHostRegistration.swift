import Foundation

// Pendaftaran host native messaging (mjr-native-host) ke Chromium.
// Saat app dibuka, manifest JSON ditulis ke folder NativeMessagingHosts
// milik Chromium (dipakai CEF di app ini), Google Chrome, dan Brave —
// semuanya user-level, tanpa sudo. Manifest menunjuk ke biner host di
// dalam bundle app (Contents/Helpers/mjr-native-host) dan hanya
// mengizinkan ekstensi upstream Mister Download Manager
// (chrome-extension://ejoleppdfgjdndddcjoehopknmlglojp/).
// Ditulis ulang tiap luncuran supaya path tetap benar kalau app dipindah.
enum NativeHostRegistration {
    static let hostName = "com.misterdownloadmanager.host"
    static let extensionID = "ejoleppdfgjdndddcjoehopknmlglojp"

    static func register() {
        let hostPath = Bundle.main.bundlePath + "/Contents/Helpers/mjr-native-host"
        guard FileManager.default.fileExists(atPath: hostPath) else { return }
        let manifest: [String: Any] = [
            "name": hostName,
            "description": "MJR Browser native messaging host",
            "path": hostPath,
            "type": "stdio",
            "allowed_origins": ["chrome-extension://\(extensionID)/"],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) else {
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dirs = [
            "Library/Application Support/Chromium/NativeMessagingHosts",
            "Library/Application Support/Google/Chrome/NativeMessagingHosts",
            "Library/Application Support/BraveSoftware/Brave-Browser/NativeMessagingHosts",
        ]
        for dir in dirs {
            let folder = home.appendingPathComponent(dir)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("\(hostName).json")
            try? data.write(to: file, options: [.atomic])
        }
    }
}
