#if !targetEnvironment(macCatalyst)
// Live Activity hanya ada di iOS: ActivityKit tidak tersedia di
// Mac Catalyst (v1.1.9). Seluruh file ini dikompilasi kosong di Mac.
import ActivityKit
import Foundation

/// Live Activity unduhan (Dynamic Island + Lock Screen), pola yang
/// sama seperti LlamaChat: satu activity untuk unduhan yang sedang
/// ditampilkan — yang pertama sedang mengunduh, atau yang terjeda
/// kalau activity sudah hidup. Selesai/gagal/dihapus = tidak ada
/// yang ditampilkan, activity diakhiri.
///
/// Update dibatasi (ganti state, atau progres bergerak >= 1%, atau
/// >= 2 detik sejak update terakhir) karena sistem membatasi
/// frekuensi update Live Activity.
///
/// Kegagalan Live Activity (mis. dimatikan pengguna, atau extension
/// tidak termuat) TIDAK mengganggu unduhan: kegagalan dicatat ke
/// log diagnostik ([LA]) dan unduhan tetap jalan normal.
///
/// iOS 16.2+: `ActivityContent`, `Activity.request` dengan
/// `ActivityContent`, `activity.update(_:)` dan `end(_:dismissalPolicy:)`
/// baru ada di 16.2 (API 16.1 memakai `contentState` langsung) —
/// gating 16.1 menggagalkan compile run #287. Target app masih
/// iOS 16.0, jadi semua pemakaian dari `DownloadStore` dibungkus
/// `if #available(iOS 16.2, *)`. Di perangkat user (iOS 26/27)
/// tidak ada bedanya; hanya iOS 16.0–16.1 yang tidak dapat Live
/// Activity, dan unduhan tetap jalan normal di sana.
@available(iOS 16.2, *)
@MainActor
final class DownloadLiveActivityCenter {
    static let shared = DownloadLiveActivityCenter()

    /// Baris "dimatikan" hanya dicatat sekali per proses: sync()
    /// memanggil start() di tiap update progres.
    private static var didLogDisabled = false

    private var activity: Activity<DownloadActivityAttributes>?
    private var adopted = false
    private var lastUpdate = Date.distantPast
    private var lastProgress = -1.0
    private var lastState: DownloadState?

    func sync(items: [DownloadItem]) {
        adoptIfNeeded(items: items)
        let activeCount = items.filter { $0.state == .downloading || $0.state == .paused }.count
        let featured = items.first { $0.state == .downloading }
            ?? (activity != nil ? items.first { $0.state == .paused } : nil)
        guard let featured else {
            end()
            return
        }
        // Jangan membangkitkan Live Activity untuk unduhan yang
        // sudah terjeda sejak sebelum app dibuka: activity hanya
        // dimulai saat unduhan berjalan. Kalau activity lama masih
        // hidup, tampilkan status terjedanya.
        if featured.state == .paused, activity == nil { return }
        let state = DownloadActivityAttributes.ContentState(
            fileName: featured.fileName,
            receivedBytes: featured.downloadedBytes,
            totalBytes: featured.totalBytes ?? 0,
            progress: featured.progress,
            stateText: featured.state == .paused ? "Terjeda" : "Mengunduh",
            speedBytesPerSec: featured.state == .downloading ? featured.speedBytesPerSec : 0,
            activeCount: activeCount
        )
        if let activity {
            if activity.attributes.downloadID != featured.id {
                // Activity lama milik unduhan lain: akhiri, lalu
                // mulai yang baru (kecuali yang tampil sedang jeda).
                end()
                if featured.state != .paused {
                    start(for: featured, state: state)
                }
                return
            }
            let now = Date()
            let progressDelta = abs(featured.progress - lastProgress)
            let stateChanged = lastState != featured.state
            guard stateChanged || progressDelta >= 0.01
                    || now.timeIntervalSince(lastUpdate) >= 2
            else { return }
            lastUpdate = now
            lastProgress = featured.progress
            lastState = featured.state
            Task { await activity.update(ActivityContent(state: state, staleDate: Date().addingTimeInterval(120))) }
        } else {
            start(for: featured, state: state)
        }
    }

    /// Adopsi activity dari peluncuran sebelumnya (unduhan yang
    /// sama masih ada), atau akhiri yang basi (unduhannya sudah
    /// tidak ada lagi) supaya island tidak menggantung.
    private func adoptIfNeeded(items: [DownloadItem]) {
        guard !adopted else { return }
        adopted = true
        let existing = Activity<DownloadActivityAttributes>.activities
        guard !existing.isEmpty else { return }
        if let match = existing.first(where: { old in items.contains { $0.id == old.attributes.downloadID } }) {
            activity = match
            MJRLog("[LA] Live Activity dipulihkan dari peluncuran sebelumnya")
        } else {
            for stale in existing {
                Task { await stale.end(nil, dismissalPolicy: .immediate) }
            }
            MJRLog("[LA] Live Activity basi diakhiri (unduhan tidak ada lagi)")
        }
    }

    private func start(
        for item: DownloadItem,
        state: DownloadActivityAttributes.ContentState
    ) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            if !Self.didLogDisabled {
                Self.didLogDisabled = true
                MJRLog("[LA] Live Activity dimatikan di Pengaturan")
            }
            return
        }
        do {
            let activity = try Activity.request(
                attributes: DownloadActivityAttributes(downloadID: item.id),
                content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(120)),
                pushType: nil
            )
            self.activity = activity
            Self.didLogDisabled = false
            lastUpdate = Date()
            lastProgress = item.progress
            lastState = item.state
            MJRLog("[LA] Live Activity dimulai: \(item.fileName)")
        } catch {
            // Live Activity tidak tersedia: unduhan tetap jalan normal.
            MJRLog("[LA] Live Activity gagal dimulai: \(error.localizedDescription)")
        }
    }

    private func end() {
        guard let activity else { return }
        self.activity = nil
        lastProgress = -1
        lastState = nil
        MJRLog("[LA] Live Activity diakhiri")
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }
}

#endif
