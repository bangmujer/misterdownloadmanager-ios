import SwiftUI
import UIKit

/// AppDelegate hanya untuk event sesi download background: saat
/// daemon sistem membangunkan app untuk event sesi (progres/selesai
/// saat app di-background/dibunuh), iOS memanggil handler ini dan
/// menitipkan completion handler yang WAJIB dipanggil setelah
/// semua event diproses — delegate sesi memanggilnya di
/// `urlSessionDidFinishEvents`.
final class MJRAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundDownloadSession.identifier else { return }
        MJRLog("[DL] event sesi background, app dibangunkan sistem")
        BackgroundDownloadSession.noteBackgroundWake()
        BackgroundDownloadSession.storeBackgroundCompletionHandler(completionHandler)
    }
}

@main
struct MJRApp: App {
    @UIApplicationDelegateAdaptor(MJRAppDelegate.self) private var appDelegate
    @StateObject private var store = DownloadStore()
    @State private var remote = RemoteServer()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                // The in-app Language choice drives SwiftUI localization:
                // Text/Button/Section literals resolve through the string
                // catalog for this locale, so picking Bahasa Indonesia
                // translates the main UI without a restart.
                .environment(\.locale, Locale(identifier: store.settings.language))
                .preferredColorScheme(colorScheme(for: store.settings.themeName))
                .tint(accent(for: store.settings.themeName))
                .onAppear {
                    RemoteSnapshot.shared.refresh(from: store.items)
                    if store.settings.remoteControlEnabled {
                        remote.start(store: store, port: UInt16(store.settings.remotePort))
                    }
                }
                .onReceive(store.$items.dropFirst()) { _ in
                    RemoteSnapshot.shared.refresh(from: store.items)
                    store.save()
                }
                .onChange(of: store.settings.remoteControlEnabled) { enabled in
                    if enabled { remote.start(store: store, port: UInt16(store.settings.remotePort)) }
                    else { remote.stop() }
                }
                // Foreground-only, ditegakkan (audit v1.2.46 M5):
                // server remote berhenti saat app ke background dan
                // nyala lagi saat kembali aktif — klaim "hanya saat
                // foreground" sebelumnya tidak ditegakkan kode.
                .onChange(of: scenePhase) { phase in
                    if phase == .background {
                        remote.stop()
                        // Tulis state segera: save() yang di-debounce
                        // bisa kehilangan mutasi terakhir kalau proses
                        // ditangguhkan sebelum jedanya habis.
                        store.saveNow()
                    } else if phase == .active, store.settings.remoteControlEnabled {
                        remote.start(store: store, port: UInt16(store.settings.remotePort))
                    }
                }
                .onOpenURL { url in
                    // mjr://add?url=… — from Shortcuts / other apps.
                    if url.scheme == "mjr", url.host == "add",
                       let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                       let value = comps.queryItems?.first(where: { $0.name == "url" })?.value {
                        _ = store.addItem(urlString: value)
                    }
                    // A script file opened from Files (share sheet /
                    // Open in) — import it as a userscript.
                    if url.isFileURL, let message = store.importOpenedScriptFile(url) {
                        store.lastImportMessage = message
                    }
                }
        }
        #if targetEnvironment(macCatalyst)
        .commands {
            MJRCommands()
        }
        #endif
    }

    private func colorScheme(for theme: String) -> ColorScheme? {
        switch theme {
        case "dark", "metro", "breeze", "premiumDark": return .dark
        case "light", "classic", "luna", "aero", "aqua", "adwaita", "premiumLight": return .light
        case "highContrast": return .dark
        default: return nil
        }
    }
    private func accent(for theme: String) -> Color {
        switch theme {
        case "classic": return .blue
        case "metro": return .teal
        case "adwaita": return .orange
        case "breeze": return .cyan
        case "luna": return .green
        case "aero": return .indigo
        case "aqua": return .mint
        case "highContrast": return .yellow
        default: return Color.mjrAccent
        }
    }
}
