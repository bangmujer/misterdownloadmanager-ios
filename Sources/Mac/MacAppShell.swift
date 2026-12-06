import SwiftUI

/// Unified Mac app shell (v1.1.20, Fase 3): the Browser tab is the
/// full-window Floating Chrome browser; every other tab lives in a
/// NavigationSplitView with the Mac app sidebar (navigation + Terbaru +
/// Favorit) and a collapsible, resizable sidebar. iPad keeps MDMSidebar
/// and iPhone keeps the tab bar — this shell is only used from
/// ContentView's Mac branch.
struct MacAppShell: View {
    @EnvironmentObject var store: DownloadStore
    @Binding var selectedTab: AppTab
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        Group {
            if selectedTab == .browser {
                BrowserView(onExitToDownloads: { selectedTab = .downloads })
            } else {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    MacAppSidebar(selectedTab: $selectedTab)
                } detail: {
                    macDetailView
                        .toolbar {
                            ToolbarItem(placement: .navigation) {
                                Button {
                                    columnVisibility = columnVisibility == .all ? .detailOnly : .all
                                } label: {
                                    Image(systemName: "sidebar.left")
                                }
                            }
                        }
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
    }

    @ViewBuilder
    private var macDetailView: some View {
        switch selectedTab {
        case .downloads:
            MacDownloadsView()
        case .ai:
            // Fase 7: AIChatView already IS the workspace — conversation
            // sidebar (overlay), projects, history, composer, model and
            // provider settings, attachments, Markdown, streaming, token
            // usage, API Tester and agent mode all live inside it.
            AIChatView()
        case .files:
            MacFilesView()
        case .tools:
            MacToolsView()
        case .browser:
            BrowserView(onExitToDownloads: { selectedTab = .downloads })
        }
    }
}

/// Mac app sidebar (v1.1.20, Fase 3): same five tabs as MDMSidebar, plus
/// Terbaru (5 riwayat browser terakhir) and Favorit (5 reading list
/// terakhir). Tapping a history/favourite entry opens it in the browser
/// via store.pendingBrowserURL — BrowserView consumes it on appear.
struct MacAppSidebar: View {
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
            if !store.browserHistory.isEmpty {
                Section("Terbaru") {
                    ForEach(store.browserHistory.suffix(5).reversed()) { entry in
                        Button { openInBrowser(entry.urlString) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "clock")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.title.isEmpty ? entry.urlString : entry.title)
                                        .lineLimit(1)
                                    Text(entry.urlString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !store.readingList.isEmpty {
                Section("Favorit") {
                    ForEach(store.readingList.suffix(5).reversed()) { item in
                        Button { openInBrowser(item.urlString) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "book")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.title.isEmpty ? item.urlString : item.title)
                                        .lineLimit(1)
                                    Text(item.urlString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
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

    private func openInBrowser(_ urlString: String) {
        store.pendingBrowserURL = urlString
        selectedTab = .browser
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
