import Darwin
import Foundation

// Bantuan soket Unix + framing pesan, dipakai bersama oleh host
// (mjr-native-host, target MJRNativeHost) dan app (target MJRBrowserNative).
// File ini masuk ke kedua target lewat project.yml — jangan pakai API
// yang hanya ada di satu target. Semua primitif di sini POSIX murni
// (tanpa Network framework) supaya tidak ada risiko API Swift 6.
enum NativeSocketIO {
    static let appSupportFolder = "MJR Browser"

    // Soket host <-> app: ~/Library/Application Support/MJR Browser/native-host.sock
    static var socketPath: String {
        #if targetEnvironment(macCatalyst)
        // homeDirectoryForCurrentUser tidak tersedia di Catalyst — ambil
        // home asli lewat getpwuid, supaya host & app sepakat di jalur yang sama
        // (NSHomeDirectory() di app Catalyst mengarah ke container, bukan home asli).
        var home = NSHomeDirectory()
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            home = String(cString: dir)
        }
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/\(appSupportFolder)/native-host.sock").path
    #else
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(appSupportFolder)/native-host.sock").path
    #endif
    }

    static func connectUnixSocket(path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathOK = path.withCString { cstr in
            withUnsafeMutableBytes(of: &addr.sun_path) { dst in
                guard let base = dst.baseAddress else { return false }
                let n = min(strlen(cstr), dst.count - 1)
                base.copyMemory(from: cstr, byteCount: n)
                return true
            }
        }
        guard pathOK else { close(fd); return -1 }
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { close(fd); return -1 }
        return fd
    }

    static func listenUnixSocket(path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathOK = path.withCString { cstr in
            withUnsafeMutableBytes(of: &addr.sun_path) { dst in
                guard let base = dst.baseAddress else { return false }
                let n = min(strlen(cstr), dst.count - 1)
                base.copyMemory(from: cstr, byteCount: n)
                return true
            }
        }
        guard pathOK else { close(fd); return -1 }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else { close(fd); return -1 }
        return fd
    }

    // Tulis semua byte (write() boleh menulis sebagian).
    @discardableResult
    static func writeAll(fd: Int32, data: Data) -> Bool {
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { ptr in
                write(fd, ptr.baseAddress!.advanced(by: sent), data.count - sent)
            }
            if n <= 0 { return false }
            sent += n
        }
        return true
    }

    // Baca sampai newline (tidak termasuk newline). Nil kalau EOF sebelum ada data.
    // Timeout baca supaya lawan yang mati tidak menggantung selamanya.
    static func readLine(fd: Int32, timeoutSeconds: Int = 30) -> Data? {
        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var data = Data()
        var byte: UInt8 = 0
        while true {
            let n = read(fd, &byte, 1)
            if n <= 0 { return data.isEmpty ? nil : data }
            if byte == 0x0A { return data }
            data.append(byte)
        }
    }

    // Baca tepat `count` byte dari fd. Nil kalau EOF sebelum lengkap.
    static func readExact(fd: Int32, count: Int) -> Data? {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            let want = min(65536, count - data.count)
            var buf = [UInt8](repeating: 0, count: want)
            let n = read(fd, &buf, want)
            if n <= 0 { return nil }
            data.append(buf, count: n)
        }
        return data
    }
}
