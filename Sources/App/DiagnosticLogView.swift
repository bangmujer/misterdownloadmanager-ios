import SwiftUI

/// In-app capture of the native diagnostic lines ([TB]/[DL]).
///
/// Swift print() output goes to the device console, which a TrollStore
/// install cannot show on-device — and the in-app DevTools panel only
/// shows the WEB page's console, so typing [TB] there evaluates
/// JavaScript and errors. This store keeps the last 300 diagnostic
/// lines in memory so they can be read, copied, and sent from inside
/// the app. Every log() also print()s, so Xcode/Console workflows
/// keep working unchanged.
final class MDMLogStore: ObservableObject {
    static let shared = MDMLogStore()
    @Published private(set) var lines: [String] = []
    private let lock = NSLock()
    private var buffer: [String] = []
    private let cap = 300

    func log(_ line: String) {
        print(line)
        lock.lock()
        buffer.append(line)
        if buffer.count > cap { buffer.removeFirst(buffer.count - cap) }
        let snapshot = buffer
        lock.unlock()
        if Thread.isMainThread {
            lines = snapshot
        } else {
            DispatchQueue.main.async { self.lines = snapshot }
        }
    }

    func clear() {
        lock.lock()
        buffer.removeAll()
        lock.unlock()
        if Thread.isMainThread {
            lines = []
        } else {
            DispatchQueue.main.async { self.lines = [] }
        }
    }
}

/// Call sites read `MDMLog("[TB] ...")` — one call both prints (device
/// console) and captures (in-app viewer).
func MDMLog(_ line: String) {
    MDMLogStore.shared.log(line)
}

/// Tools hub → Log Diagnostik: the captured native diagnostic lines,
/// newest last, selectable and copyable. Open it, tap Hapus, run the
/// test, come back here, tap Salin, and paste the lines into chat.
struct DiagnosticLogView: View {
    @StateObject private var log = MDMLogStore.shared
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            Text("Baris [TB]/[DL] dari diagnostik aplikasi. Panel DevTools hanya menampilkan console halaman web — log ini tidak muncul di sana.")
                .font(.caption)
                .foregroundStyle(Color.mdmMuted)
                .padding()
            if log.lines.isEmpty {
                MDMEmptyState(icon: "list.bullet.rectangle", title: "Belum ada log", message: "Jalankan dulu unduhan Terabox atau YouTube, lalu kembali ke sini.")
            } else {
                List {
                    ForEach(log.lines.indices, id: \.self) { index in
                        Text(log.lines[index])
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                .listStyle(.plain)
            }
        }
        .background(Color.mdmBackground)
        .navigationTitle("Log Diagnostik")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack {
                    Button(copied ? "Tersalin" : "Salin") {
                        UIPasteboard.general.string = log.lines.joined(separator: "\n")
                        copied = true
                        MDMHaptics.tap()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                    }
                    .disabled(log.lines.isEmpty)
                    Button("Hapus", role: .destructive) { log.clear() }
                        .disabled(log.lines.isEmpty)
                }
            }
        }
    }
}
