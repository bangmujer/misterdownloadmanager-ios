import SwiftUI

/// Sidebar bersama iPad + Mac (v1.1.9): tampilannya BEDA dari iOS —
/// bukan tab bar bawah, melainkan sidebar berseksi ala Mail/Finder
/// dengan badge jumlah unduhan aktif. Dipakai ContentView (iPad) dan
/// cabang Mac di ContentView (Catalyst). iPhone tetap pakai TabView.
struct MDMSidebar: View {
    @EnvironmentObject var store: DownloadStore
    @Binding var selectedTab: AppTab

    var body: some View {
        List(selection: selection) {
            Section("Peramban") {
                Label("Browser", systemImage: "globe")
                    .tag(AppTab.browser)
            }
            Section("Unduhan") {
                HStack {
                    Label("Downloads", systemImage: "arrow.down.circle")
                    Spacer()
                    if activeDownloadCount > 0 {
                        Text("\(activeDownloadCount)")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.mdmAccent, in: Capsule())
                    }
                }
                .tag(AppTab.downloads)
            }
            Section("Berkas") {
                Label("My Files", systemImage: "folder")
                    .tag(AppTab.files)
            }
            Section("Alat") {
                Label("AI", systemImage: "sparkles")
                    .tag(AppTab.ai)
                Label("Tools", systemImage: "wrench.and.screwdriver")
                    .tag(AppTab.tools)
            }
            Section {
                Text("Mister Download Manager \(appVersion)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Mister Download Manager")
    }

    private var selection: Binding<AppTab?> {
        Binding(get: { selectedTab }, set: { if let tab = $0 { selectedTab = tab } })
    }

    private var activeDownloadCount: Int {
        store.items.filter { $0.state == .downloading }.count
    }

    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
    }
}
