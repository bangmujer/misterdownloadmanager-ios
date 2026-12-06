import Foundation

// Entry point mjr-native-host (target MJRNativeHost, command-line tool).
// Logika lengkap ada di NativeHostCore.swift; proses ini berjalan sampai
// stdin ditutup (Chrome menutupnya saat port native messaging dilepas).
NativeHost().run()
