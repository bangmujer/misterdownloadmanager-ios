import CefSwiftUI
import SwiftUI

// MDM Native (macOS AppKit + CEF/Chromium) — slice 1: kerangka + browser.
// Catalyst (MDMMac) tidak disentuh; ini app Mac baru di sampingnya.
// CefSwiftApp menggantikan App: sebelum SwiftUI jalan, CefSwift memasang
// NSApplication subclass yang dibutuhkan Chromium dan menginisialisasi
// runtime CEF. Konfigurasi default (.embedded) cukup untuk slice 1.
@main
struct MDMNativeApp: CefSwiftApp {
    var body: some Scene {
        WindowGroup {
            NativeBrowserView()
        }
    }
}
