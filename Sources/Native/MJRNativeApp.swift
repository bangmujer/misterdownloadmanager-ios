import CefSwiftUI
import SwiftUI

// MJR Browser Native (macOS AppKit + CEF/Chromium) — slice 1: kerangka + browser.
// Catalyst (MJRBrowserMac) tidak disentuh; ini app Mac baru di sampingnya.
// CefSwiftApp menggantikan App: sebelum SwiftUI jalan, CefSwift memasang
// NSApplication subclass yang dibutuhkan Chromium dan menginisialisasi
// runtime CEF.
@main
struct MJRNativeApp: CefSwiftApp {
    // Konfigurasi runtime: default CefSwift (.init()) + ekstensi Web Store
    // yang disimpan user + Widevine eksplisit otomatis. Default .init()
    // SUDAH mengaktifkan Widevine (.automatic) dan component updater;
    // ini ditulis eksplisit supaya niatnya jelas, bukan mengandalkan default.
    // (Bukan .embedded — preset itu mematikan Widevine, component updater,
    // dan translate Chromium.)
    @MainActor static var runtimeConfiguration: CefRuntime.Configuration {
        var config = CefRuntime.Configuration()
        config.extensions = NativeExtensions.configuredExtensions()
        config.services.protectedMedia = .automatic
        return config
    }

    init() {
        // Daftarkan host native messaging + jalankan server soketnya,
        // supaya ekstensi Chrome (upstream Mister Download Manager) bisa menyerahkan unduhan
        // ke app ini.
        NativeHostRegistration.register()
        NativeHostServer.start()
        // AdBlock (slice 3): muat aturan Ghostery di background, pasang ke
        // profil CEF begitu siap — tab yang sudah terbuka ikut terblokir.
        NativeAdBlock.shared.startLoading()
        // Filter kosmetik (lanjutan slice 3): aturan css-display-none
        // Ghostery — dimuat di background bersama AdBlock.
        NativeCosmeticFilter.shared.startLoading()
    }

    var body: some Scene {
        WindowGroup {
            NativeBrowserView()
        }
    }
}
