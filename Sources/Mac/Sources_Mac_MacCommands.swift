import SwiftUI

/// Nama notifikasi yang dipakai menu bar macOS untuk bicara dengan
/// ContentView / BrowserView (v1.1.9+). Menu (Commands) tidak bisa memegang
/// state view langsung, jadi perintah dikirim lewat NotificationCenter.
extension Notification.Name {
    /// Buka sheet "Add URL…" (Unduhan Baru, Cmd+N).
    static let mdmNewDownload = Notification.Name("mdmNewDownload")
    /// Pindah tab; userInfo["tab"] berisi String ("downloads",
    /// "browser", "ai", "files", "tools").
    static let mdmSelectTab = Notification.Name("mdmSelectTab")
    /// Tampilkan/sembunyikan sidebar browser Mac (Floating Chrome, v1.1.20).
    static let mdmToggleSidebar = Notification.Name("mdmToggleSidebar")
    /// Buka Settings (Cmd+,).
    static let mdmOpenSettings = Notification.Name("mdmOpenSettings")
}

#if targetEnvironment(macCatalyst)
/// Menu bar macOS (Catalyst, v1.1.9; diperluas v1.1.20): File → Unduhan Baru
/// (Cmd+N) + Buka Downloads (Cmd+J), Lihat → pindah tab (Cmd+1…Cmd+5) +
/// sidebar (Cmd+Shift+B), app menu → Settings (Cmd+,). Tidak ada di iOS:
/// struct ini hanya dikompilasi di Catalyst.
struct MDMCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Unduhan Baru…") {
                NotificationCenter.default.post(name: .mdmNewDownload, object: nil)
            }
            .keyboardShortcut("n", modifiers: .command)
            Button("Buka Downloads") {
                selectTab("downloads")
            }
            .keyboardShortcut("j", modifiers: .command)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                NotificationCenter.default.post(name: .mdmOpenSettings, object: nil)
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        CommandMenu("Lihat") {
            Button("Downloads") { selectTab("downloads") }
                .keyboardShortcut("1", modifiers: .command)
            Button("Browser") { selectTab("browser") }
                .keyboardShortcut("2", modifiers: .command)
            Button("AI") { selectTab("ai") }
                .keyboardShortcut("3", modifiers: .command)
            Button("My Files") { selectTab("files") }
                .keyboardShortcut("4", modifiers: .command)
            Button("Tools") { selectTab("tools") }
                .keyboardShortcut("5", modifiers: .command)
            Divider()
            Button("Tampilkan/Sembunyikan Sidebar") {
                NotificationCenter.default.post(name: .mdmToggleSidebar, object: nil)
            }
            .keyboardShortcut("b", modifiers: [.command, .shift])
        }
    }

    private func selectTab(_ name: String) {
        NotificationCenter.default.post(name: .mdmSelectTab, object: nil, userInfo: ["tab": name])
    }
}
#endif
