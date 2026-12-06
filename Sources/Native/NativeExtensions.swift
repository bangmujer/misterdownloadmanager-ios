import AppKit
import CefChromium
import CefSwiftUI
import Foundation
import SwiftUI

// Ekstensi Chrome di app Mac native (CEF/CefSwift).
//
// Cara pasang dari Chrome Web Store: app menyimpan ID ekstensi (32 huruf a-p)
// di UserDefaults; CefSwift menuliskannya ke "External Extensions" Chromium
// saat start, Chromium mengunduh + memasangnya sendiri di latar belakang dan
// menjaganya tetap terbaru. Jadi ekstensi yang ditambahkan mulai jalan di
// luncuran berikutnya. "Load unpacked" langsung jalan tanpa restart.
// Static namespace (tanpa ObservableObject) supaya tidak ada risiko
// isolasi Swift 6: state UI dipegang View dengan @State.
enum NativeExtensions {
    static let webStoreIDsKey = "mjr.native.extensions.webstore"

    static var configuredWebStoreIDs: [String] {
        get { UserDefaults.standard.stringArray(forKey: webStoreIDsKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: webStoreIDsKey) }
    }

    // Konfigurasi runtime CEF: ekstensi Web Store yang sudah disimpan.
    static func configuredExtensions() -> [CefRuntime.Configuration.Extension] {
        configuredWebStoreIDs.map { CefRuntime.Configuration.Extension.webStore($0) }
    }

    // Terima URL toko lengkap atau ID mentah; kembalikan ID 32 huruf (a-p) atau nil.
    static func parseWebStoreID(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: String
        if let url = URL(string: trimmed),
           let last = url.pathComponents.last, last != "/" {
            candidate = last
        } else {
            candidate = trimmed
        }
        guard candidate.count == 32,
              candidate.allSatisfy({ ("a"..."p").contains($0) })
        else { return nil }
        return candidate
    }

    static func addWebStoreID(_ id: String) {
        var ids = configuredWebStoreIDs
        guard !ids.contains(id) else { return }
        ids.append(id)
        configuredWebStoreIDs = ids
    }

    static func refresh(page: CefPage) async throws -> [CefExtension] {
        try await page.profile.extensions.refresh()
    }

    static func setEnabled(_ enabled: Bool, id: CefExtension.ID, page: CefPage) async throws {
        try await page.profile.extensions.setEnabled(enabled, for: id)
    }

    static func uninstall(id: CefExtension.ID, page: CefPage) async throws {
        try await page.profile.extensions.uninstall(id)
    }

    static func reload(id: CefExtension.ID, page: CefPage) async throws {
        try await page.profile.extensions.reload(id)
    }

    // Pilih folder ekstensi (berisi manifest.json) lalu muat langsung.
    static func loadUnpacked(page: CefPage) async throws -> CefExtension {
        // NSOpenPanel is MainActor-isolated in Swift 6 — show it on the main actor.
        let url: URL? = await MainActor.run {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.message = "Pilih folder ekstensi (yang berisi manifest.json)"
            guard panel.runModal() == .OK else { return nil }
            return panel.url
        }
        guard let url else {
            throw NativeExtensionError.cancelled
        }
        return try await page.profile.extensions.loadUnpacked(at: url)
    }

    enum NativeExtensionError: Error, LocalizedError {
        case cancelled

        var errorDescription: String? {
            switch self {
            case .cancelled: return "Pemilihan folder dibatalkan."
            }
        }
    }

    static func sourceText(_ source: CefExtension.InstallSource) -> String {
        switch source {
        case .webStore: return "Chrome Web Store"
        case .unpacked: return "Load unpacked"
        case .external: return "Dari app"
        case .installedByDefault: return "Bawaan"
        case .policy: return "Kebijakan"
        case .other: return "Lainnya"
        }
    }
}

struct NativeExtensionsView: View {
    let page: CefPage
    @State private var installed: [CefExtension] = []
    @State private var newIDText = ""
    @State private var addMessage: String?
    @State private var lastError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ekstensi").font(.title2)

            HStack {
                TextField("Tempel URL atau ID Chrome Web Store", text: $newIDText)
                    .textFieldStyle(.roundedBorder)
                Button("Tambah") { addFromStore() }
            }
            Text("Ekstensi dari Web Store diunduh Chromium di latar belakang dan aktif di luncuran berikutnya.")
                .font(.caption).foregroundStyle(.secondary)
            if let message = addMessage {
                Text(message).font(.caption)
            }

            Button("Load Unpacked…") {
                Task {
                    do {
                        _ = try await NativeExtensions.loadUnpacked(page: page)
                        await reloadList()
                    } catch NativeExtensions.NativeExtensionError.cancelled {
                        // Diam — user batal memilih folder.
                    } catch {
                        lastError = error.localizedDescription
                    }
                }
            }

            Divider()

            if installed.isEmpty {
                Text("Belum ada ekstensi terpasang.").foregroundStyle(.secondary)
            } else {
                List(installed) { item in
                    extensionRow(item)
                }
            }

            if let error = lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding()
        .frame(minWidth: 560, minHeight: 420)
        .task { await reloadList() }
    }

    private func extensionRow(_ item: CefExtension) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(item.name).font(.headline)
                Text("v\(item.version) · \(NativeExtensions.sourceText(item.installSource))")
                    .font(.caption).foregroundStyle(.secondary)
                if !item.description.isEmpty {
                    Text(item.description).font(.caption).lineLimit(2)
                }
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { item.isEnabled },
                set: { value in
                    Task {
                        do {
                            try await NativeExtensions.setEnabled(value, id: item.id, page: page)
                            await reloadList()
                        } catch {
                            lastError = error.localizedDescription
                        }
                    }
                }
            ))
            .labelsHidden()
            Button("Muat ulang") {
                Task {
                    do {
                        try await NativeExtensions.reload(id: item.id, page: page)
                        await reloadList()
                    } catch {
                        lastError = error.localizedDescription
                    }
                }
            }
            Button("Hapus") {
                Task {
                    do {
                        try await NativeExtensions.uninstall(id: item.id, page: page)
                        await reloadList()
                    } catch {
                        lastError = error.localizedDescription
                    }
                }
            }
        }
    }

    private func addFromStore() {
        guard let id = NativeExtensions.parseWebStoreID(from: newIDText) else {
            addMessage = "ID tidak valid — tempel URL Chrome Web Store atau ID 32 hurufnya."
            return
        }
        NativeExtensions.addWebStoreID(id)
        newIDText = ""
        addMessage = "Ditambahkan. Ekstensi terpasang otomatis saat app dibuka lagi."
    }

    private func reloadList() async {
        do {
            installed = try await NativeExtensions.refresh(page: page)
        } catch {
            lastError = error.localizedDescription
        }
    }
}
