#if !targetEnvironment(macCatalyst)
import ActivityKit
import Foundation

/// Atribut Live Activity untuk unduhan MJR Browser (Dynamic Island + Lock
/// Screen), pola yang sama seperti LlamaChat.
///
/// File ini dipakai DUA target yang berbeda modul: app utama (yang
/// meminta, memperbarui, dan mengakhiri activity dari
/// `DownloadLiveActivityCenter`) dan widget extension (yang menggambar
/// Dynamic Island + Lock Screen). Karena itu:
/// - hanya bergantung pada ActivityKit/Foundation (aman untuk
///   extension yang API-only),
/// - semua properti + init dideklarasikan `public` (init memberwise
///   bawaan Swift itu internal dan tidak terlihat antar modul).
/// - `@available(iOS 16.1, *)`: target app masih iOS 16.0, dan
///   ActivityKit baru ada di 16.1; extension-nya sendiri menarget
///   16.1 sehingga di sana anotasi ini selalu terpenuhi.
@available(iOS 16.1, *)
public struct DownloadActivityAttributes: ActivityAttributes {

    public struct ContentState: Codable, Hashable {
        public var fileName: String
        public var receivedBytes: Int64
        public var totalBytes: Int64
        public var progress: Double
        public var stateText: String
        public var speedBytesPerSec: Double
        /// Jumlah unduhan aktif (mengunduh + terjeda) saat state ini
        /// dibuat; 1 kalau hanya unduhan yang ditampilkan yang aktif.
        public var activeCount: Int

        public init(
            fileName: String,
            receivedBytes: Int64,
            totalBytes: Int64,
            progress: Double,
            stateText: String,
            speedBytesPerSec: Double,
            activeCount: Int
        ) {
            self.fileName = fileName
            self.receivedBytes = receivedBytes
            self.totalBytes = totalBytes
            self.progress = progress
            self.stateText = stateText
            self.speedBytesPerSec = speedBytesPerSec
            self.activeCount = activeCount
        }

        public var percentText: String {
            "\(Int((progress * 100).rounded()))%"
        }

        /// Nama tampil: buang embel-embel "; ..." yang kadang
        /// menempel dari header Content-Disposition (pernah tampil
        /// di lock screen sebagai "model-Q5_K_M.gguf; filename...").
        /// Perbaikan sumbernya ada di parser probe; ini jaring
        /// pengaman tampilan untuk item yang namanya sudah telanjur
        /// tersimpan begitu.
        public var displayFileName: String {
            let cut = fileName.split(separator: ";", maxSplits: 1).first.map(String.init) ?? fileName
            return cut.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        public var speedText: String {
            guard speedBytesPerSec > 0 else { return "—" }
            let speed = ByteCountFormatter.string(fromByteCount: Int64(speedBytesPerSec), countStyle: .file)
            return "\(speed)/dtk"
        }

        public var sizeText: String {
            let received = ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file)
            guard totalBytes > 0 else { return received }
            let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            return "\(received) / \(total)"
        }

        /// Perkiraan sisa waktu dari kecepatan saat ini; "Sisa —"
        /// kalau total atau kecepatan belum diketahui.
        public var etaText: String {
            guard totalBytes > 0, speedBytesPerSec > 0 else { return "Sisa —" }
            let remaining = max(0, totalBytes - receivedBytes)
            let seconds = Int((Double(remaining) / speedBytesPerSec).rounded())
            if seconds >= 3600 {
                return "Sisa ± \(seconds / 3600) j \((seconds % 3600) / 60) m"
            } else if seconds >= 60 {
                return "Sisa ± \(seconds / 60) m"
            } else {
                return "Sisa ± \(seconds) dtk"
            }
        }

        public var detailText: String {
            var parts: [String] = [stateText]
            let received = ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file)
            if totalBytes > 0 {
                let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
                parts.append("\(received) / \(total)")
            } else {
                parts.append(received)
            }
            if speedBytesPerSec > 0 {
                let speed = ByteCountFormatter.string(fromByteCount: Int64(speedBytesPerSec), countStyle: .file)
                parts.append("\(speed)/dtk")
            }
            if activeCount > 1 {
                parts.append("\(activeCount) unduhan")
            }
            return parts.joined(separator: " · ")
        }
    }

    /// ID unduhan yang ditampilkan. Dipakai app utama untuk
    /// mengenali activity yang masih hidup dari peluncuran
    /// sebelumnya (adopsi, bukan duplikat).
    public var downloadID: UUID

    public init(downloadID: UUID) {
        self.downloadID = downloadID
    }
}

#endif
