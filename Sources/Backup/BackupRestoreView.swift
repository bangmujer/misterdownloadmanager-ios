import SwiftUI
import UniformTypeIdentifiers
import UIKit

// MARK: - Backup & restore screen (v1.1.22)
//
// Lives in Settings → Backup & Restore. Export builds one .tgz (see
// BackupRestore.swift) and hands it to the share sheet — save it to
// Files, AirDrop it, keep it somewhere safe. Import reads a .tgz back
// and reloads every store live; no restart needed.
//
// The passphrase is never stored anywhere: it only derives the vault
// key while the backup is built or opened. Forget it and the vault
// half of the backup is unrecoverable — the screen says so plainly.

struct BackupRestoreView: View {
    @EnvironmentObject var store: DownloadStore

    @State private var includeFiles = true
    @State private var downloadsCount = 0
    @State private var downloadsBytes: Int64 = 0
    @State private var hasSecrets = false
    @State private var passphrase = ""
    @State private var confirmPassphrase = ""
    @State private var busy = false
    @State private var exportMessage: String?
    @State private var exportError: String?
    @State private var shareURL: URL?
    @State private var restoreMessage: String?
    @State private var restoreError: String?
    @State private var showingRestorePassphrase = false
    @State private var pickedURL: URL?
    @State private var restorePassphrase = ""
    @State private var picker = BackupFilePickerPresenter()

    private var passphraseValid: Bool {
        !hasSecrets || (passphrase.count >= 4 && passphrase == confirmPassphrase)
    }

    var body: some View {
        Group {
            Section("Buat Backup") {
                Toggle("Sertakan file unduhan", isOn: $includeFiles)
                Text("\(downloadsCount) berkas unduhan, \(formatBytes(downloadsBytes)). Matikan kalau backup hanya untuk pindah data — file bisa diunduh ulang nanti.")
                    .font(.caption).foregroundStyle(.secondary)
                if hasSecrets {
                    SecureField("Passphrase backup (min. 4 karakter)", text: $passphrase)
                    SecureField("Ulangi passphrase", text: $confirmPassphrase)
                    if !passphrase.isEmpty && passphrase != confirmPassphrase {
                        Text("Passphrase belum sama.").font(.caption).foregroundStyle(.red)
                    }
                    Text("Kata sandi, kunci debrid, token remote, dan secret API Tester dienkripsi dengan passphrase ini. Jangan sampai lupa — tidak ada cara memulihkannya.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Tidak ada kata sandi atau kunci tersimpan, jadi backup ini tidak terenkripsi.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button(busy ? "Membuat backup…" : "Buat Backup (.tgz)") { Task { await makeBackup() } }
                    .disabled(busy || !passphraseValid)
                if let shareURL {
                    ShareLink(item: shareURL) {
                        Label("Bagikan / Simpan \(shareURL.lastPathComponent)", systemImage: "square.and.arrow.up")
                    }
                }
                if let exportMessage {
                    Text(exportMessage).font(.caption).foregroundStyle(.secondary)
                }
                if let exportError {
                    Text(exportError).font(.caption).foregroundStyle(.red)
                }
            }

            Section("Pulihkan dari Backup") {
                Text("Jeda dulu unduhan yang sedang berjalan. Unduhan yang sedang berjalan di dalam backup dipulihkan sebagai dijeda, dan segmen yang belum selesai tidak ikut — unduhan itu mulai lagi dari awal.")
                    .font(.caption).foregroundStyle(.secondary)
                Button(busy ? "Memulihkan…" : "Pilih file backup (.tgz)") { pickBackupFile() }
                    .disabled(busy)
                if let restoreMessage {
                    Text(restoreMessage).font(.caption).foregroundStyle(.secondary)
                }
                if let restoreError {
                    Text(restoreError).font(.caption).foregroundStyle(.red)
                }
            }

            Section("Yang ikut di-backup") {
                Text("Riwayat & pengaturan unduhan, pengaturan browser, history, reading list, tab browser, chat AI, dan daftar request API Tester — plus file di folder Downloads kalau dicentang. Kata sandi & kunci hanya ikut dalam bentuk terenkripsi (vault).")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Simpan file .tgz di tempat aman. Untuk pindah ke app baru (MJR Browser): buat backup di app ini, pasang app baru, lalu pulihkan dari file yang sama.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { refreshInventory() }
        .sheet(isPresented: $showingRestorePassphrase) {
            NavigationStack {
                Form {
                    Section {
                        SecureField("Passphrase backup", text: $restorePassphrase)
                        Text("Backup ini berisi kata sandi/kunci terenkripsi. Masukkan passphrase yang dipakai saat membuat backup.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Section {
                        Button("Pulihkan") {
                            showingRestorePassphrase = false
                            Task { await runRestore(passphrase: restorePassphrase.isEmpty ? nil : restorePassphrase) }
                        }
                        .disabled(restorePassphrase.isEmpty)
                        Button("Batal", role: .cancel) { showingRestorePassphrase = false }
                    }
                }
                .navigationTitle("Passphrase Backup")
            }
        }
    }

    private func refreshInventory() {
        let inventory = BackupEngine.downloadsInventory()
        downloadsCount = inventory.count
        downloadsBytes = inventory.bytes
        hasSecrets = BackupEngine.hasSecrets(passwords: store.passwords)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func makeBackup() async {
        busy = true
        exportMessage = nil
        exportError = nil
        shareURL = nil
        defer { busy = false }
        // Flush the live state to disk first so the backup holds the
        // latest values, not the last autosave.
        store.save()
        store.saveBrowserSettings()
        store.saveBrowserHistory()
        store.saveReadingList()
        let include = includeFiles
        let pass: String? = hasSecrets ? passphrase : nil
        let passwords = store.passwords
        do {
            let (url, summary) = try await Task.detached {
                try BackupEngine.makeBackup(passwords: passwords, includeFiles: include, passphrase: pass)
            }.value
            shareURL = url
            exportMessage = "Backup jadi: \(summary.fileName) (\(formatBytes(summary.totalBytes))) — \(summary.jsonFileCount) berkas data, \(summary.downloadsFileCount) file unduhan, \(summary.loginCount) login, \(summary.secretCount) kunci. Bagikan/simpan lewat tombol di atas."
            refreshInventory()
        } catch {
            exportError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func pickBackupFile() {
        picker.present { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                pickedURL = url
                restorePassphrase = ""
                Task { await runRestore(passphrase: nil) }
            case .failure:
                break
            }
        }
    }

    private func runRestore(passphrase: String?) async {
        guard let url = pickedURL else { return }
        busy = true
        restoreMessage = nil
        restoreError = nil
        defer { busy = false }
        let passwords = store.passwords
        do {
            let summary = try await Task.detached {
                try BackupEngine.restore(from: url, passphrase: passphrase, passwords: passwords)
            }.value
            store.reloadFromDisk()
            restoreMessage = "Dipulihkan: \(summary.jsonFilesRestored) berkas data, \(summary.downloadsFilesRestored) file unduhan, \(summary.loginsRestored) login, \(summary.secretsRestored) kunci\(summary.hadVault ? " (vault dibuka)" : ""). Semua data sudah dimuat ulang — tidak perlu restart."
        } catch let error as BackupError {
            switch error {
            case .passphraseRequired:
                showingRestorePassphrase = true
            default:
                restoreError = error.errorDescription
            }
        } catch {
            restoreError = error.localizedDescription
        }
    }
}

// MARK: - Document picker (UIKit, not .fileImporter)
//
// .fileImporter silently drops selections when presented from the
// settings sheet (proven with the script picker) — present the UIKit
// picker from the top view controller instead, same as the script and
// extension import presenters.

final class BackupFilePickerPresenter: NSObject, UIDocumentPickerDelegate {
    private var onPick: ((Result<[URL], Error>) -> Void)?

    func present(onPick: @escaping (Result<[URL], Error>) -> Void) {
        self.onPick = onPick
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        Self.topViewController()?.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let pick = onPick
        onPick = nil
        controller.dismiss(animated: true)
        pick?(.success(urls))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onPick = nil
        controller.dismiss(animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) else { return nil }
        var top = window.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}
