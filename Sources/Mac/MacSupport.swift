import Foundation

/// macOS (Mac Catalyst) support lives in this folder (v1.1.7+).
///
/// MJR Browser's iOS target builds for Mac via Catalyst; anything that only
/// makes sense on the Mac — or that must be compiled out on iOS —
/// goes here behind `#if targetEnvironment(macCatalyst)` guards.
/// The Catalyst target (MJRBrowserMac) + Universal DMG packaging land in
/// v1.1.9; this file only reserves the folder so the structure is visible.
#if targetEnvironment(macCatalyst)
enum MacSupport {
    /// True when the app runs as a Catalyst app on macOS.
    static let isMac = true
}
#else
enum MacSupport {
    /// False on iOS: the same module also builds for iPhone/iPad.
    static let isMac = false
}
#endif
