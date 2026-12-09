import AppKit
import SwiftUI

// UI tabel unduhan Mac native (slice 2): daftar unduhan dari
// NativeDownloadIntake — mesinnya sudah ada (host v2/v3: probe + 8 segmen
// paralel + resume, HLS, YouTube + merge), yang kurang hanya tampilannya.
// Intake bukan ObservableObject (state-nya dijaga NSLock, dipanggil dari
// thread apa pun), jadi view model mengambil snapshot berkala selagi sheet
// terbuka. Referensi tampilan: MacDownloadsView (Catalyst) — dibaca saja,
// tidak diubah. Warna di sini warna sistem: DesignSystem iOS (.mjrAccent
// dll) tidak ada di target native.

/// View model tabel unduhan native: polling snapshot intake tiap 0,5 detik
/// + aksi pause/resume/remove. Semua akses intake aman thread (dikunci di
/// dalam), dan model sendiri @MainActor supaya @Published aman dibaca view.
@MainActor
final class NativeDownloadsModel: ObservableObject {
    @Published private(set) var records: [NativeDownloadIntake.Record] = []
    @Published var filter: NativeDownloadFilter = .all
    @Published var query = ""
    @Published var sort: NativeDownloadSort = .newest

    private var lastSignature = ""

    /// Ambil snapshot terbaru dari intake; terbitkan hanya kalau ada yang
    /// berubah, supaya List tidak di-render ulang tiap tick saat idle.
    func refresh() {
        let fresh = NativeDownloadIntake.shared.allRecords()
        let signature = fresh.map {
            "\($0.id)|\($0.status)|\($0.received)|\($0.total)|\($0.speed)"
        }.joined(separator: ";")
        guard signature != lastSignature else { return }
        lastSignature = signature
        records = fresh
    }

    func pause(id: Int) { _ = NativeDownloadIntake.shared.pause(id: id); refresh() }
    func resume(id: Int) { _ = NativeDownloadIntake.shared.resume(id: id); refresh() }
    func remove(id: Int) { _ = NativeDownloadIntake.shared.remove(id: id); refresh() }

    func pauseAll() {
        for record in records where record.status == "Downloading" {
            _ = NativeDownloadIntake.shared.pause(id: record.id)
        }
        refresh()
    }

    func resumeAll() {
        for record in records where record.status == "Paused" || record.status == "Error" {
            _ = NativeDownloadIntake.shared.resume(id: record.id)
        }
        refresh()
    }

    var activeCount: Int { records.filter { $0.status == "Downloading" }.count }
    var resumableCount: Int { records.filter { $0.status == "Paused" || $0.status == "Error" }.count }
    var totalSpeed: Double { records.filter { $0.status == "Downloading" }.reduce(0) { $0 + $1.speed } }
}

enum NativeDownloadFilter: String, CaseIterable, Identifiable {
    case all, active, paused, completed, failed
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "Semua"
        case .active: return "Aktif"
        case .paused: return "Jeda"
        case .completed: return "Selesai"
        case .failed: return "Gagal"
        }
    }
}

enum NativeDownloadSort: String, CaseIterable, Identifiable {
    case newest, oldest, name, largest
    var id: String { rawValue }
    var title: String {
        switch self {
        case .newest: return "Terbaru"
        case .oldest: return "Terlama"
        case .name: return "Nama A–Z"
        case .largest: return "Terbesar"
        }
    }
}

/// Jendela Unduhan native: tabel + filter status, cari, urutkan, dan menu
/// konteks dengan aksi nyata. Dibuka dari tombol toolbar browser atau
/// Cmd+J (lihat NativeBrowserView).
struct NativeDownloadsView: View {
    @StateObject private var model = NativeDownloadsModel()
    /// Kandidat hapus yang menunggu konfirmasi: remove() menghapus
    /// berkas tujuan dari disk, jadi tidak boleh jalan tanpa
    /// konfirmasi (audit v1.2.46, Critical UI/UX).
    @State private var deleteCandidate: NativeDownloadIntake.Record?
    @State private var showingDeleteConfirm = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            filterBar
            Divider()
            if model.records.isEmpty {
                emptyState(
                    title: "Belum ada unduhan",
                    detail: "Unduhan dari ekstensi Chrome akan muncul di sini.")
            } else if filteredItems.isEmpty {
                emptyState(
                    title: "Tidak ada yang cocok",
                    detail: "Coba ubah filter atau kata kunci pencarian.")
            } else {
                List {
                    ForEach(filteredItems, id: \.id) { record in
                        NativeDownloadRow(record: record)
                            .contextMenu { rowMenu(record) }
                    }
                }
                .listStyle(.plain)
            }
            Divider()
            footerBar
        }
        .frame(minWidth: 680, minHeight: 440)
        .alert("Hapus unduhan ini?", isPresented: $showingDeleteConfirm, presenting: deleteCandidate) { record in
            Button("Hapus", role: .destructive) { model.remove(id: record.id) }
            Button("Batal", role: .cancel) { deleteCandidate = nil }
        } message: { record in
            Text("Berkas \"\(record.file)\" juga akan dihapus dari disk. Tindakan ini tidak bisa dibatalkan.")
        }
        // Polling berhenti sendiri saat sheet ditutup (.task dibatalkan).
        .task {
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Text("Unduhan").font(.title3.weight(.semibold))
            Spacer()
            Button("Jeda Semua") { model.pauseAll() }
                .disabled(model.activeCount == 0)
            Button("Lanjutkan Semua") { model.resumeAll() }
                .disabled(model.resumableCount == 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var filterBar: some View {
        VStack(spacing: 8) {
            Picker("Filter", selection: $model.filter) {
                ForEach(NativeDownloadFilter.allCases) { f in
                    Text(f.title).tag(f)
                }
            }
            .pickerStyle(.segmented)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Cari unduhan…", text: $model.query)
                    .textFieldStyle(.plain)
                Menu {
                    Picker("Urutkan", selection: $model.sort) {
                        ForEach(NativeDownloadSort.allCases) { s in
                            Text(s.title).tag(s)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            if model.activeCount > 0 {
                Text("\(model.activeCount) aktif • \(nativeFormatSpeed(model.totalSpeed))")
            } else if !model.records.isEmpty {
                Text("\(model.records.count) unduhan")
            } else {
                Text("Tidak ada unduhan aktif")
            }
            Spacer()
            Button("Buka Folder Unduhan") {
                if let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
                    NSWorkspace.shared.open(dir)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func emptyState(title: String, detail: String) -> some View {
        ZStack {
            VStack(spacing: 12) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.title3.weight(.semibold))
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .mjrGlassCard(cornerRadius: 20)
            .padding()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var filteredItems: [NativeDownloadIntake.Record] {
        var list = model.records
        switch model.filter {
        case .all: break
        case .active: list = list.filter { $0.status == "Downloading" }
        case .paused: list = list.filter { $0.status == "Paused" }
        case .completed: list = list.filter { $0.status == "Complete" }
        case .failed: list = list.filter { $0.status == "Error" }
        }
        let q = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            list = list.filter {
                $0.file.localizedCaseInsensitiveContains(q)
                    || $0.url.localizedCaseInsensitiveContains(q)
            }
        }
        switch model.sort {
        case .newest: list.sort { $0.createdAt > $1.createdAt }
        case .oldest: list.sort { $0.createdAt < $1.createdAt }
        case .name: list.sort { $0.file.localizedStandardCompare($1.file) == .orderedAscending }
        case .largest: list.sort { $0.size > $1.size }
        }
        return list
    }

    @ViewBuilder
    private func rowMenu(_ record: NativeDownloadIntake.Record) -> some View {
        if record.status == "Downloading" {
            Button("Jeda") { model.pause(id: record.id) }
        }
        if record.status == "Paused" {
            Button("Lanjutkan") { model.resume(id: record.id) }
        }
        if record.status == "Error" {
            Button("Coba lagi") { model.resume(id: record.id) }
        }
        Divider()
        Button("Buka File") { openFile(record) }
            .disabled(!fileExists(record))
        Button("Tampilkan di Finder") { showInFinder(record) }
            .disabled(!fileExists(record))
        Divider()
        // Hapus di intake juga menghapus file tujuannya: label ikut niat
        // user — "Batalkan" untuk unduhan yang masih jalan, "Hapus" untuk
        // yang sudah selesai/gagal. Selalu lewat konfirmasi dulu.
        Button(record.status == "Downloading" || record.status == "Paused" ? "Batalkan" : "Hapus", role: .destructive) {
            deleteCandidate = record
            showingDeleteConfirm = true
        }
    }

    private func fileURL(_ record: NativeDownloadIntake.Record) -> URL {
        URL(fileURLWithPath: record.destination)
    }

    private func fileExists(_ record: NativeDownloadIntake.Record) -> Bool {
        FileManager.default.fileExists(atPath: record.destination)
    }

    private func openFile(_ record: NativeDownloadIntake.Record) {
        NSWorkspace.shared.open(fileURL(record))
    }

    private func showInFinder(_ record: NativeDownloadIntake.Record) {
        NSWorkspace.shared.activateFileViewerSelecting([fileURL(record)])
    }
}

/// Satu baris tabel unduhan (gaya Mac, mirip MacDownloadTableRow): ikon
/// status, nama + host/ukuran, % + kecepatan/status, dan progress bar.
struct NativeDownloadRow: View {
    var record: NativeDownloadIntake.Record

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: stateIcon)
                .foregroundStyle(stateColor)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.file)
                    .font(.subheadline)
                    .lineLimit(1)
                Text("\(hostText) • \(sizeText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(percentText)
                    .font(.caption.monospacedDigit())
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 88, alignment: .trailing)
            if let progress {
                ProgressView(value: progress)
                    .frame(width: 110)
            } else if record.status == "Downloading" {
                // HLS (total = jumlah part, bukan byte) atau ukuran belum
                // diketahui: progres tak tentu.
                ProgressView()
                    .frame(width: 110)
            }
        }
        .padding(.vertical, 4)
        .help(record.error ?? record.url)
    }

    private var hostText: String {
        URL(string: record.url)?.host ?? record.url
    }

    private var sizeText: String {
        if record.size > 0 { return nativeFormatBytes(record.size) }
        if record.status == "Complete" { return nativeFormatBytes(record.received) }
        return "Ukuran tidak diketahui"
    }

    /// Progres 0...1, atau nil kalau tidak bisa dihitung (HLS: total =
    /// jumlah part, bukan byte; atau ukuran belum diketahui).
    private var progress: Double? {
        if record.status == "Complete" { return 1 }
        guard record.kind != "hls", record.total > 0 else { return nil }
        return min(1, max(0, Double(record.received) / Double(record.total)))
    }

    private var percentText: String {
        if let progress { return "\(Int(progress * 100))%" }
        if record.status == "Complete" { return "100%" }
        return "—"
    }

    private var statusLine: String {
        switch record.status {
        case "Downloading": return nativeFormatSpeed(record.speed)
        case "Paused": return "Jeda"
        case "Complete": return "Selesai"
        case "Error": return record.error ?? "Gagal"
        default: return record.status
        }
    }

    private var stateIcon: String {
        switch record.status {
        case "Downloading": return "arrow.down.circle.fill"
        case "Paused": return "pause.circle.fill"
        case "Complete": return "checkmark.circle.fill"
        case "Error": return "exclamationmark.circle.fill"
        default: return "questionmark.circle"
        }
    }

    private var stateColor: Color {
        switch record.status {
        case "Downloading": return .accentColor
        case "Paused": return .orange
        case "Complete": return .green
        case "Error": return .red
        default: return .secondary
        }
    }
}

/// Kecepatan: nativeFormatBytes dipakai bersama dari NativeDesign.swift
/// (slice 4) — jangan definisikan ulang di sini (duplikat top-level
/// dengan nama + signature sama = error compile, walau fileprivate).
fileprivate func nativeFormatSpeed(_ bytesPerSec: Double) -> String {
    nativeFormatBytes(Int64(bytesPerSec)) + "/dtk"
}
