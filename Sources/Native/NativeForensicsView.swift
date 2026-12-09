import AppKit
import CefSwiftUI
import SwiftUI
import UniformTypeIdentifiers

// Panel Rekam Forensik native (port ringkas ForensicsView iOS):
// pilih host, mulai/berhenti rekam, filter + cari, daftar event,
// detail event (header/body/token/resep/decode/cURL/replay/endpoint),
// statistik, intercept/breakpoint, pindai, ekspor, baseline.
// Yang TIDAK di-port dari panel iOS (lihat laporan slice): screenshot
// event, grafik/timeline DRM, peta pelacak, diff DOM, cookie pihak
// ketiga, bandingkan rekaman tersimpan, replay berurutan, dan semua
// builder ekspor (HAR/PHP/Postman/OpenAPI/dll) — JSON + HTML cukup
// untuk ekspor inti.
struct NativeForensicsView: View {
    var tabManager: NativeTabManager
    @State private var store = NativeForensicsStore.shared
    @State private var selectedHost: String? = nil
    @State private var filter = "Semua"
    @State private var search = ""
    @State private var detailEvent: ForensicEvent?
    @State private var breakpointEvent: ForensicEvent?
    @State private var showingIntercept = false
    @State private var showingStats = false
    @State private var showingScans = false
    @State private var diff: ForensicDiff?
    @State private var showingDiff = false
    @State private var showingClearHost = false
    @State private var exportMessage: String?
    @State private var lastExportURL: URL?
    /// v1.2.52: mode Daftar/Linimasa (item 6), filter lanjutan + cakupan
    /// pencarian lintas-host (R2-7), dan sheet fitur baru.
    @State private var viewMode = "Daftar"
    @State private var statusClass = "Semua"
    @State private var methodFilter = "Semua"
    @State private var minDurationMs = 0
    @State private var searchScope = "Host ini"
    @State private var showingSessions = false
    @State private var showingAutoRecord = false
    @State private var showingCustody = false
    @State private var showingCompareEvents = false
    @State private var showingAISummary = false
    @State private var showingHARImport = false

    private var selectedPage: CefPage? { tabManager.selectedTab?.page }

    /// Website yang punya rekaman, paling banyak event dulu.
    private var hosts: [String] {
        store.events.keys.sorted { (store.events[$0]?.count ?? 0) > (store.events[$1]?.count ?? 0) }
    }

    /// Website yang sedang ditampilkan: pilihan user, atau host tab aktif
    /// kalau ada rekamannya, atau rekaman terbesar.
    private var activeHost: String {
        if let h = selectedHost, store.events[h] != nil { return h }
        let current = tabManager.selectedTab?.page.url?.host()
        if let c = current, store.events[c] != nil { return c }
        return hosts.first ?? current ?? "web"
    }

    private var hostEvents: [ForensicEvent] { store.events[activeHost] ?? [] }

    private var filters: [String] { ["Semua", "Request", "Token", "HMAC", "Media", "WebSocket", "EventSource", "DOM", "Pelacak", "Cookie", "Kunci", "Eval", "WASM", "Intercept", "WebRTC", "SW/Cache", "IndexedDB", "Waterfall", "DRM", "GraphQL", "Izin", "Console", "Penyimpanan", "Ditandai"] }

    private var methodsInEvents: [String] {
        ["Semua"] + Array(Set(searchBase.map { $0.method.uppercased() }.filter { !$0.isEmpty })).sorted()
    }

    /// Dasar pencarian: host aktif saja, atau semua host (R2-7).
    private var searchBase: [ForensicEvent] {
        if searchScope == "Semua host" {
            return store.events.values.flatMap { $0 }.sorted { $0.time < $1.time }
        }
        return hostEvents
    }

    private var filtered: [ForensicEvent] {
        var list: [ForensicEvent]
        if viewMode == "Linimasa" {
            list = searchBase
        } else {
            switch filter {
            case "Request": list = searchBase.filter { $0.kind == .request }
            case "Token": list = searchBase.filter { !$0.tokens.isEmpty }
            case "HMAC": list = searchBase.filter { $0.kind == .hmac }
            case "Media": list = searchBase.filter { $0.isMedia || $0.m3u8 != nil }
            case "WebSocket": list = searchBase.filter { $0.kind == .ws }
            case "EventSource": list = searchBase.filter { $0.kind == .sse }
            case "DOM": list = searchBase.filter { $0.kind == .dom }
            case "Pelacak": list = searchBase.filter { $0.kind == .track }
            case "Cookie": list = searchBase.filter { e in
                e.kind == .request && (e.resHeaders.keys.contains { $0.lowercased() == "set-cookie" } || e.reqHeaders.keys.contains { $0.lowercased() == "cookie" })
            }
            case "Kunci": list = searchBase.filter { $0.kind == .key || $0.kind == .hash }
            case "Eval": list = searchBase.filter { $0.kind == .eval }
            case "WASM": list = searchBase.filter { $0.kind == .wasm }
            case "Intercept": list = searchBase.filter { $0.kind == .intercept }
            case "WebRTC": list = searchBase.filter { $0.kind == .webrtc }
            case "SW/Cache": list = searchBase.filter { $0.kind == .sw }
            case "IndexedDB": list = searchBase.filter { $0.kind == .idb }
            case "Waterfall": list = searchBase.filter { $0.kind == .perf }
            case "DRM": list = searchBase.filter { $0.kind == .drm }
            case "GraphQL": list = searchBase.filter { $0.isGraphQL }
            case "Izin": list = searchBase.filter { $0.kind == .permission }
            case "Console": list = searchBase.filter { $0.kind == .console }
            case "Penyimpanan": list = searchBase.filter { $0.kind == .storage }
            case "Ditandai": list = searchBase.filter { $0.flagged }
            default: list = searchBase
            }
        }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            list = list.filter { e in
                e.url.lowercased().contains(q) || e.method.lowercased().contains(q) || e.message.lowercased().contains(q)
                || e.hex.lowercased().contains(q) || e.keyInfo.lowercased().contains(q) || e.stack.lowercased().contains(q)
                || e.reqBody.lowercased().contains(q) || e.resBody.lowercased().contains(q)
                || e.direction.lowercased().contains(q)
                || e.tokens.contains { $0.value.lowercased().contains(q) || $0.name.lowercased().contains(q) }
            }
        }
        if statusClass != "Semua", let cls = Int(statusClass.prefix(1)) {
            list = list.filter { $0.status / 100 == cls }
        }
        if methodFilter != "Semua" {
            list = list.filter { $0.method.uppercased() == methodFilter }
        }
        if minDurationMs > 0 {
            list = list.filter { $0.durationMs >= minDurationMs }
        }
        if viewMode == "Linimasa" { list.sort { $0.time < $1.time } }
        return list
    }

    /// Diagnosis "kenapa video nggak jalan" dari event host aktif.
    private var drmDiagnosis: [(level: String, text: String)] {
        NativeForensics.diagnoseDRM(hostEvents: hostEvents)
    }

    private var currentHost: String {
        tabManager.selectedTab?.page.url?.host() ?? activeHost
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Baris 1: host + rekam + hapus.
                HStack(spacing: 8) {
                    Picker("Situs", selection: $selectedHost) {
                        ForEach(hosts, id: \.self) { h in
                            Text(h + " (\(store.events[h]?.count ?? 0))").tag(Optional(h))
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 280)
                    Button(store.recording ? "Berhenti" : "Mulai Rekam") {
                        if store.recording {
                            store.stopRecording(page: selectedPage)
                        } else {
                            store.startRecording(host: currentHost, page: selectedPage)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    if store.recording {
                        Button(store.paused ? "Lanjut" : "Jeda") {
                            if store.paused { store.resumeRecording(page: selectedPage) } else { store.pauseRecording(page: selectedPage) }
                        }
                        Text(store.paused ? "Jeda" : "Merekam…")
                            .font(.caption).foregroundStyle(store.paused ? .orange : .red)
                    }
                    Toggle("DRM saja", isOn: $store.drmOnly)
                    Button("Hapus") { showingClearHost = true }
                        .help("Hapus rekaman situs ini")
                    Spacer()
                    Text("\(hostEvents.count) event")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(8)
                Divider()
                // Baris 2: ekspor + alat.
                HStack(spacing: 8) {
                    Menu("Ekspor") {
                        Button("Ekspor JSON") { exportJSON() }
                        Button("Ekspor laporan HTML") { exportHTML() }
                        Button("Ekspor storage") { exportStorage() }
                    }
                    Button("Statistik") { showingStats = true }
                    Button("Intercept") { showingIntercept = true }
                    Button("Pindai") { showingScans = true }
                    Button("Sesi") { showingSessions = true }
                    Button("Rule rekam-otomatis") { showingAutoRecord = true }
                    Button("Bandingkan event") { showingCompareEvents = true }
                    Button("Impor HAR") { showingHARImport = true }
                    Button("Ringkasan AI") { showingAISummary = true }
                    Button("Custody") { showingCustody = true }
                    Button("Simpan baseline") { store.saveForensicBaseline(host: activeHost) }
                    Button("Bandingkan baseline") { compareBaseline() }
                    Spacer()
                    if let msg = exportMessage {
                        Text(msg).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    if let url = lastExportURL {
                        Button("Buka di Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                Divider()
                // Banner breakpoint: request tertahan menunggu keputusan.
                if let bp = store.pendingBreakpoint {
                    HStack(spacing: 8) {
                        Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
                        Text("Breakpoint: \(bp.method) \(bp.url)").font(.caption).lineLimit(1)
                        Spacer()
                        Button("Lanjutkan") { resolveBreakpoint(bp, action: "continue") }
                        Button("Batalkan") { resolveBreakpoint(bp, action: "cancel") }
                        Button("Ubah…") { breakpointEvent = bp }
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.12))
                    Divider()
                }
                // Diff storage sesudah rekaman berhenti.
                if !store.storageDiff.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Storage berubah selama rekaman:").font(.caption).bold()
                        ForEach(store.storageDiff, id: \.self) { Text($0).font(.caption2) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color(nsColor: .controlBackgroundColor))
                    Divider()
                }
                // Filter + cari.
                HStack(spacing: 8) {
                    Picker("Tampilan", selection: $viewMode) {
                        Text("Daftar").tag("Daftar")
                        Text("Linimasa").tag("Linimasa")
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 200)
                    Picker("Cakupan", selection: $searchScope) {
                        Text("Host ini").tag("Host ini")
                        Text("Semua host").tag("Semua host")
                    }
                    .pickerStyle(.menu)
                    Picker("Status", selection: $statusClass) {
                        ForEach(["Semua", "2xx", "3xx", "4xx", "5xx"], id: \.self) { Text($0).tag($0) }
                    }
                    .pickerStyle(.menu)
                    Picker("Method", selection: $methodFilter) {
                        ForEach(methodsInEvents, id: \.self) { Text($0).tag($0) }
                    }
                    .pickerStyle(.menu)
                    Picker("Durasi", selection: $minDurationMs) {
                        Text("Semua durasi").tag(0)
                        Text("≥ 100 ms").tag(100)
                        Text("≥ 500 ms").tag(500)
                        Text("≥ 1 dtk").tag(1000)
                    }
                    .pickerStyle(.menu)
                    Spacer()
                    if let dropped = store.droppedCount[activeHost], dropped > 0 {
                        Text("\(dropped) event lama terbuang (batas \(NativeForensicsStore.forensicEventCap)).")
                            .font(.caption2).foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                if viewMode == "Daftar" {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(filters, id: \.self) { f in
                                Button(f) { filter = f }
                                    .buttonStyle(.plain)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(filter == f ? Color.accentColor.opacity(0.2) : Color(nsColor: .controlBackgroundColor))
                                    .clipShape(Capsule())
                                    .font(.caption)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 6)
                    }
                } else {
                    Text("Linimasa: semua jenis event digabung urut waktu; filter jenis tidak dipakai, pencarian + filter lanjutan tetap berlaku.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.bottom, 4)
                }
                TextField("Cari URL, method, token, stack…", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 8).padding(.bottom, 6)
                // Temuan DRM penting.
                if !drmDiagnosis.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(drmDiagnosis, id: \.text) { d in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: d.level == "error" ? "xmark.octagon.fill" : d.level == "warning" ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                    .foregroundStyle(d.level == "error" ? .red : d.level == "warning" ? .orange : .green)
                                Text(d.text).font(.caption)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color(nsColor: .controlBackgroundColor))
                    Divider()
                }
                // Daftar event.
                if filtered.isEmpty {
                    ContentUnavailableView(
                        hostEvents.isEmpty ? "Belum ada rekaman" : "Tidak ada event yang cocok",
                        systemImage: "magnifyingglass.circle",
                        description: Text(hostEvents.isEmpty ? "Tekan \"Mulai Rekam\", lalu pakai halaman seperti biasa — fetch, XHR, crypto, dan DRM tercatat di sini." : "Coba filter atau kata kunci lain."))
                } else {
                    List {
                        ForEach(filtered) { event in
                            Button { detailEvent = event } label: {
                                NativeForensicRowView(event: event)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Rekam Forensik — \(activeHost)")
            .sheet(item: $detailEvent) { event in
                NativeForensicDetailView(event: event, hostEvents: hostEvents, host: activeHost, onAnnotate: { id, flagged, note in
                    store.annotateEvent(id: id, host: activeHost, flagged: flagged, note: note)
                })
            }
            .sheet(item: $breakpointEvent) { event in
                NativeBreakpointSheet(event: event, store: store, page: selectedPage)
            }
            .sheet(isPresented: $showingIntercept) {
                NativeInterceptRulesView(store: store, page: selectedPage)
            }
            .sheet(isPresented: $showingStats) {
                NativeForensicStatsView(allEvents: store.events)
            }
            .sheet(isPresented: $showingScans) {
                NativeForensicScansView(store: store, page: selectedPage)
            }
            .sheet(isPresented: $showingDiff) {
                if let diff {
                    NativeForensicDiffView(diff: diff)
                }
            }
            .sheet(isPresented: $showingSessions) {
                NativeForensicSessionsView(store: store, host: activeHost)
            }
            .sheet(isPresented: $showingAutoRecord) {
                NativeAutoRecordRulesView(store: store)
            }
            .sheet(isPresented: $showingCustody) {
                NativeCustodyLogView()
            }
            .sheet(isPresented: $showingCompareEvents) {
                NativeCompareEventsView(events: hostEvents, host: activeHost)
            }
            .sheet(isPresented: $showingAISummary) {
                NativeForensicAISummaryView(host: activeHost, events: hostEvents)
            }
            .fileImporter(isPresented: $showingHARImport, allowedContentTypes: [UTType(filenameExtension: "har") ?? .json, .json], allowsMultipleSelection: false) { result in
                if case let .success(urls) = result, let url = urls.first {
                    let name = "Impor " + url.deletingPathExtension().lastPathComponent
                    if let data = try? Data(contentsOf: url) { store.importHARSession(data: data, name: name) }
                }
            }
            .alert("Hapus rekaman situs ini?", isPresented: $showingClearHost) {
                Button("Hapus", role: .destructive) { store.clear(host: activeHost) }
                Button("Batal", role: .cancel) {}
            } message: {
                Text("Seluruh event forensik yang terekam untuk \(activeHost) akan dihapus dan tidak bisa dikembalikan.")
            }
        }
        .frame(minWidth: 900, minHeight: 600)
    }

    // MARK: - Aksi

    private func resolveBreakpoint(_ event: ForensicEvent, action: String) {
        store.resolveBreakpoint(event, action: action, newURL: nil, newHeaders: nil, newBody: nil, page: selectedPage)
    }

    private func exportJSON() {
        if let url = store.exportJSON(host: activeHost, pageURL: selectedPage?.url?.absoluteString ?? "") {
            lastExportURL = url
            exportMessage = "JSON tersimpan: " + url.lastPathComponent
        } else {
            exportMessage = "Gagal ekspor JSON."
        }
    }

    private func exportHTML() {
        if let url = NativeForensicsExport.exportHTML(host: activeHost, events: hostEvents, startTime: store.startTime, storageDiff: store.storageDiff) {
            lastExportURL = url
            exportMessage = "HTML tersimpan: " + url.lastPathComponent
        } else {
            exportMessage = "Gagal ekspor HTML."
        }
    }

    private func exportStorage() {
        guard let page = selectedPage else { exportMessage = "Tidak ada tab aktif."; return }
        Task {
            if let url = await store.exportStorage(page: page, host: activeHost) {
                lastExportURL = url
                exportMessage = "Storage tersimpan: " + url.lastPathComponent
            } else {
                exportMessage = "Gagal ekspor storage."
            }
        }
    }

    private func compareBaseline() {
        guard let baseline = store.loadForensicBaseline(host: activeHost) else {
            exportMessage = "Belum ada baseline untuk situs ini — tekan \"Simpan baseline\" dulu."
            return
        }
        diff = ForensicDiff.compute(baseline: baseline, current: hostEvents)
        showingDiff = true
    }
}

// MARK: - Baris event

struct NativeForensicRowView: View {
    var event: ForensicEvent

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(event.kind.rawValue.uppercased())
                .font(.caption2).bold()
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(kindColor.opacity(0.18))
                .foregroundStyle(kindColor)
                .clipShape(Capsule())
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if !event.method.isEmpty { Text(event.method).font(.caption).bold() }
                    Text(event.url.isEmpty ? event.message : event.url)
                        .font(.caption).lineLimit(1).truncationMode(.middle)
                }
                HStack(spacing: 8) {
                    Text(NativeForensicsView.timeString(event.time)).font(.caption2).foregroundStyle(.secondary)
                    if event.status != 0 { Text("HTTP \(event.status)").font(.caption2).foregroundStyle(.secondary) }
                    if event.durationMs != 0 { Text("\(event.durationMs) ms").font(.caption2).foregroundStyle(.secondary) }
                    if !event.tokens.isEmpty { Text("\(event.tokens.count) token").font(.caption2).foregroundStyle(.orange) }
                    if !event.message.isEmpty && event.url.isEmpty { Text(event.message).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                }
            }
            Spacer()
        }
        .padding(.vertical, 2)
    }

    private var kindColor: Color {
        switch event.kind {
        case .request: return .blue
        case .hmac: return .orange
        case .key, .hash: return .purple
        case .drm: return .red
        case .ws: return .teal
        case .sse: return .cyan
        case .eval, .wasm: return .brown
        case .intercept: return .orange
        case .track: return .gray
        case .dom: return .indigo
        case .webrtc: return .mint
        case .sw, .idb: return .green
        case .perf: return .yellow
        case .permission: return .mint
        case .console: return .red
        case .storage: return .gray
        }
    }
}

extension NativeForensicsView {
    static func timeString(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }

    static func copyToClipboard(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
    }
}

// MARK: - Detail event

struct NativeForensicDetailView: View {
    var event: ForensicEvent
    var hostEvents: [ForensicEvent]
    var host: String
    var onAnnotate: ((UUID, Bool, String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var showingReplay = false
    @State private var copiedNote: String?
    @State private var flaggedState = false
    @State private var noteState = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    flagSection
                    summarySection
                    if event.kind == .drm { drmSection }
                    if !event.tokens.isEmpty { tokensSection }
                    bodySection(title: "Body permintaan", text: event.reqBody)
                    bodySection(title: "Body jawaban", text: event.resBody)
                    headersSection(title: "Header permintaan", headers: event.reqHeaders)
                    headersSection(title: "Header jawaban", headers: event.resHeaders)
                    if !event.hex.isEmpty || !event.b64.isEmpty {
                        decodeSection(title: "Hex / Base64", text: event.hex.isEmpty ? event.b64 : event.hex)
                    }
                    if !event.stack.isEmpty {
                        detailSection(title: "Stack") {
                            Text(event.stack).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                    if let perf = event.perf { perfSection(perf) }
                    if let m3u8 = event.m3u8 { m3u8Section(m3u8) }
                    endpointsSection
                    graphqlSection
                    extraKindSection
                    jsonSection
                    jwtSection
                    actionsSection
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle((event.method.isEmpty ? event.kind.rawValue : event.method) + " — detail")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Selesai") { dismiss() }
                }
            }
            .sheet(isPresented: $showingReplay) { NativeReplayView(event: event) }
        }
        .frame(minWidth: 720, minHeight: 600)
    }

    private var flagSection: some View {
        detailSection(title: "Tandai & catatan") {
            VStack(alignment: .leading, spacing: 6) {
                if event.flagged { Text("Event ini ditandai ⭐").font(.caption).foregroundStyle(.orange) }
                if onAnnotate != nil {
                    Toggle("Ditandai", isOn: $flaggedState)
                        .font(.caption)
                        .onChange(of: flaggedState) { _ in onAnnotate?(event.id, flaggedState, noteState) }
                    TextField("Catatan untuk event ini…", text: $noteState)
                        .font(.caption)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { onAnnotate?(event.id, flaggedState, noteState) }
                    Button("Simpan catatan") { onAnnotate?(event.id, flaggedState, noteState) }
                        .font(.caption)
                }
                if !event.note.isEmpty { Text("Catatan: " + event.note).font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .onAppear { flaggedState = event.flagged; noteState = event.note }
    }

    private var graphqlSection: some View {
        Group {
            if event.isGraphQL {
                detailSection(title: "GraphQL") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Operasi: " + (event.gqlOperation.isEmpty ? "?" : event.gqlOperation)).font(.caption)
                        let keys = graphqlVariableKeys(event.reqBody)
                        if !keys.isEmpty { Text("Kunci variables (bukan nilainya): " + keys.joined(separator: ", ")).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
            }
        }
    }

    private func graphqlVariableKeys(_ body: String) -> [String] {
        guard let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vars = obj["variables"] as? [String: Any] else { return [] }
        return vars.keys.sorted()
    }

    private var extraKindSection: some View {
        Group {
            if event.kind == .permission || event.kind == .console || event.kind == .storage {
                detailSection(title: event.kind == .permission ? "Izin" : event.kind == .console ? "Error halaman" : "Penyimpanan") {
                    VStack(alignment: .leading, spacing: 4) {
                        if !event.message.isEmpty { Text(event.message).font(.caption).textSelection(.enabled) }
                        if !event.stack.isEmpty { Text(event.stack).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled) }
                    }
                }
            }
        }
    }

    private var jsonBody: (label: String, value: Any)? {
        for (label, text) in [("Response", event.resBody), ("Request", event.reqBody)] {
            guard text.count < 200_000, !text.isEmpty, let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) else { continue }
            return (label, obj)
        }
        return nil
    }

    private var jsonSection: some View {
        Group {
            if let jb = jsonBody {
                detailSection(title: "Pohon JSON (" + jb.label + ")") {
                    NativeJSONTreeView(value: jb.value, label: "root")
                }
            }
        }
    }

    private var jwtSection: some View {
        Group {
            if let jwt = NativeForensics.firstFullJWT(in: event), let payload = NativeForensics.decodeJWTPayload(jwt) {
                detailSection(title: "Payload JWT (lengkap, klaim sensitif disamarkan)") {
                    Text(payload).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
    }

    // MARK: - Bagian-bagian

    private var summarySection: some View {
        detailSection(title: "Ringkasan") {
            VStack(alignment: .leading, spacing: 4) {
                kv("Jenis", event.kind.rawValue)
                if !event.method.isEmpty { kv("Method", event.method) }
                if !event.url.isEmpty { kv("URL", event.url) }
                if event.status != 0 { kv("Status", "\(event.status)") }
                if event.durationMs != 0 { kv("Durasi", "\(event.durationMs) ms") }
                kv("Waktu", NativeForensicsView.timeString(event.time))
                if !event.mimeType.isEmpty { kv("MIME", event.mimeType) }
                if !event.finalURL.isEmpty { kv("URL akhir", event.finalURL) }
                if event.redirected { kv("Redirect", "ya") }
                if event.isGraphQL { kv("GraphQL", event.gqlOperation) }
                if event.isMedia { kv("Media", "ya") }
                if !event.message.isEmpty { kv("Pesan", event.message) }
                if !event.keyInfo.isEmpty { kv("Kunci", event.keyInfo) }
                if !event.frame.isEmpty { kv("Frame", event.frame) }
                if !event.videoState.isEmpty { kv("Video", event.videoState) }
                if !event.algo.isEmpty { kv("Algoritma", event.algo) }
                if !event.hash.isEmpty { kv("Hash", event.hash) }
                if !event.direction.isEmpty { kv("Arah", event.direction) }
            }
        }
    }

    private var drmSection: some View {
        detailSection(title: "DRM") {
            VStack(alignment: .leading, spacing: 4) {
                if !event.message.isEmpty { Text(event.message).font(.caption) }
                if !event.drmSystem.isEmpty { kv("Sistem", event.drmSystem) }
                if !event.drmSession.isEmpty { kv("Sesi", event.drmSession) }
                if event.drmLicense { kv("Lisensi", "diminta") }
                if !event.challengeProto.isEmpty { kv("Challenge", event.challengeProto) }
                if !event.drmKids.isEmpty {
                    Text("KID:").font(.caption).bold()
                    ForEach(event.drmKids, id: \.self) { Text($0).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                }
            }
        }
    }

    private var tokensSection: some View {
        detailSection(title: "Token (\(event.tokens.count))") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(event.tokens) { token in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(token.kind).font(.caption).bold()
                            Text(token.name).font(.caption)
                            Text(token.location).font(.caption2).foregroundStyle(.secondary)
                        }
                        Text(token.value).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        if !token.detail.isEmpty { Text(token.detail).font(.caption2).foregroundStyle(.secondary) }
                        if token.kind == "JWT", let d = NativeForensics.decodeJWT(token.value) {
                            Text("alg \(d.alg) · exp \(d.exp) · iss \(d.iss) · sub \(d.sub) · \(d.keys) klaim")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        if let hmac = token.linkedHMAC {
                            Text("HMAC terkait: " + hmac).font(.caption2).foregroundStyle(.orange)
                        }
                        let recipe = NativeForensics.buildRecipe(token: token, hostEvents: hostEvents)
                        DisclosureGroup("Resep: " + recipe.title) {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(recipe.steps, id: \.self) { Text("• " + $0).font(.caption) }
                                if recipe.canRegenerate {
                                    Text("Bisa dibuat ulang dari resep ini (sesi sendiri).").font(.caption2).foregroundStyle(.green)
                                }
                                Button("Salin resep (Markdown)") {
                                    NativeForensicsView.copyToClipboard(recipe.markdown)
                                    copiedNote = "Resep disalin."
                                }
                                .font(.caption)
                            }
                        }
                        .font(.caption)
                        if let issuer = NativeForensics.issuingRequest(for: token, hostEvents: hostEvents) {
                            Text("Request penerbit: \(issuer.method) \(issuer.url)").font(.caption2).foregroundStyle(.secondary)
                        }
                        Button("Salin token") {
                            NativeForensicsView.copyToClipboard(token.value)
                            copiedNote = "Token disalin."
                        }
                        .font(.caption)
                    }
                    Divider()
                }
            }
        }
    }

    private func bodySection(title: String, text: String) -> some View {
        Group {
            if !text.isEmpty {
                detailSection(title: title) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        let decodings = AutoDecoder.decodings(for: text)
                        if !decodings.isEmpty {
                            Text("Decode otomatis:").font(.caption).bold()
                            ForEach(decodings) { d in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(d.label).font(.caption2).bold()
                                    Text(d.value).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func decodeSection(title: String, text: String) -> some View {
        detailSection(title: title) {
            VStack(alignment: .leading, spacing: 6) {
                Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                ForEach(AutoDecoder.decodings(for: text)) { d in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.label).font(.caption2).bold()
                        Text(d.value).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func headersSection(title: String, headers: [String: String]) -> some View {
        Group {
            if !headers.isEmpty {
                detailSection(title: title) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(headers.keys.sorted(), id: \.self) { k in
                            HStack(alignment: .top, spacing: 6) {
                                Text(k + ":").font(.caption).bold().frame(width: 160, alignment: .leading)
                                Text(headers[k] ?? "").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
    }

    private func perfSection(_ perf: PerfSnapshot) -> some View {
        detailSection(title: "Waterfall") {
            VStack(alignment: .leading, spacing: 4) {
                if let nav = perf.navigation {
                    kv("Halaman", nav.url)
                    kv("Mulai", "\(nav.start) ms")
                    kv("Durasi", "\(nav.dur) ms")
                    kv("DOMContentLoaded", "\(nav.dcl) ms")
                    kv("Load", "\(nav.load) ms")
                    kv("Transfer", "\(nav.tx) KB")
                }
                if !perf.resources.isEmpty {
                    Text("Resource terberat:").font(.caption).bold().padding(.top, 4)
                    ForEach(Array(perf.resources.sorted { $0.dur > $1.dur }.prefix(10).enumerated()), id: \.offset) { _, r in
                        HStack(spacing: 6) {
                            Text("\(r.dur) ms").font(.caption2).frame(width: 60, alignment: .trailing)
                            Text(r.type).font(.caption2).foregroundStyle(.secondary)
                            Text(r.name).font(.caption2).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
            }
        }
    }

    private func m3u8Section(_ m: M3U8Info) -> some View {
        detailSection(title: "M3U8") {
            VStack(alignment: .leading, spacing: 4) {
                kv("Master", m.isMaster ? "ya" : "tidak")
                kv("Variant", "\(m.variants)")
                kv("Segmen", "\(m.segments)")
                if !m.drm.isEmpty { kv("DRM", m.drm) }
                if !m.drmKeyURI.isEmpty { kv("Key URI", m.drmKeyURI) }
                if !m.drmKeyIV.isEmpty { kv("Key IV", m.drmKeyIV) }
                if !m.tokenParams.isEmpty { kv("Token di URL", m.tokenParams.joined(separator: ", ")) }
            }
        }
    }

    private var endpointsSection: some View {
        let endpoints = EndpointExtractor.extract(from: hostEvents, pageHost: host)
        return Group {
            if !endpoints.isEmpty {
                detailSection(title: "Endpoint API di situs ini (\(min(endpoints.count, 10)))") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(endpoints.prefix(10))) { ep in
                            HStack(spacing: 6) {
                                Text(ep.method).font(.caption2).bold()
                                Text(ep.baseURL).font(.caption2).lineLimit(1).truncationMode(.middle)
                                Text("×\(ep.count)").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private var actionsSection: some View {
        detailSection(title: "Aksi") {
            HStack(spacing: 8) {
                Button("Salin cURL") {
                    NativeForensicsView.copyToClipboard(CurlBuilder.command(for: event))
                    copiedNote = "cURL disalin."
                }
                Button("Replay…") { showingReplay = true }
                    .disabled(event.kind != .request)
                Button("Salin JSON event") {
                    let enc = JSONEncoder()
                    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                    enc.dateEncodingStrategy = .iso8601
                    if let data = try? enc.encode(event), let s = String(data: data, encoding: .utf8) {
                        NativeForensicsView.copyToClipboard(s)
                        copiedNote = "JSON disalin."
                    }
                }
                Spacer()
                if let note = copiedNote { Text(note).font(.caption).foregroundStyle(.green) }
            }
        }
    }

    // MARK: - Pembantu tampilan

    private func detailSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func kv(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label + ":").font(.caption).bold().frame(width: 110, alignment: .leading)
            Text(value).font(.caption).textSelection(.enabled)
        }
    }
}

// MARK: - Replay request (port ReplayView iOS)

private struct NativeReplayView: View {
    var event: ForensicEvent
    @Environment(\.dismiss) private var dismiss
    @State private var urlText: String
    @State private var method: String
    @State private var headersText: String
    @State private var bodyText: String
    @State private var stripAuth = false
    @State private var authOverride = ""
    @State private var delaySeconds: Double = 0
    @State private var sending = false
    @State private var responseText = ""

    init(event: ForensicEvent) {
        self.event = event
        _urlText = State(initialValue: event.url)
        _method = State(initialValue: event.method.isEmpty ? "GET" : event.method)
        _headersText = State(initialValue: event.reqHeaders.map { $0.key + ": " + $0.value }.sorted().joined(separator: "\n"))
        _bodyText = State(initialValue: event.reqBody)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                TextField("URL", text: $urlText).textFieldStyle(.roundedBorder)
                HStack {
                    TextField("Method", text: $method).textFieldStyle(.roundedBorder).frame(width: 100)
                    Stepper("Tunda \(Int(delaySeconds)) dtk", value: $delaySeconds, in: 0...30, step: 1)
                    Spacer()
                    Toggle("Hapus auth", isOn: $stripAuth)
                }
                TextField("Authorization: Bearer … (ganti token)", text: $authOverride).textFieldStyle(.roundedBorder)
                Text("Header (satu per baris, \"Kunci: Nilai\"):").font(.caption).bold()
                TextEditor(text: $headersText).font(.system(.caption, design: .monospaced)).frame(height: 90)
                    .border(Color(nsColor: .separatorColor))
                Text("Body:").font(.caption).bold()
                TextEditor(text: $bodyText).font(.system(.caption, design: .monospaced)).frame(height: 90)
                    .border(Color(nsColor: .separatorColor))
                HStack {
                    Button(sending ? "Mengirim…" : "Kirim ulang") { send() }.disabled(sending)
                        .buttonStyle(.borderedProminent)
                    Spacer()
                    Text("Replay dikirim dari Mac ini (URLSession), bukan dari tab — cookie tab tidak ikut.").font(.caption2).foregroundStyle(.secondary)
                }
                if !responseText.isEmpty {
                    Text("Jawaban:").font(.caption).bold()
                    ScrollView {
                        Text(responseText).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Spacer()
            }
            .padding()
            .navigationTitle("Replay — \(event.method) \(event.url)")
            .toolbar { ToolbarItem(placement: .primaryAction) { Button("Selesai") { dismiss() } } }
        }
        .frame(minWidth: 700, minHeight: 620)
    }

    private func send() {
        guard let url = URL(string: urlText) else { responseText = "URL tidak valid."; return }
        sending = true
        Task {
            var req = URLRequest(url: url, timeoutInterval: 30)
            req.httpMethod = method
            for line in headersText.components(separatedBy: .newlines) {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                req.setValue(String(parts[1]).trimmingCharacters(in: .whitespaces), forHTTPHeaderField: String(parts[0]).trimmingCharacters(in: .whitespaces))
            }
            if stripAuth {
                req.setValue(nil, forHTTPHeaderField: "Authorization")
                req.setValue(nil, forHTTPHeaderField: "Cookie")
            }
            if !authOverride.isEmpty { req.setValue("Bearer " + authOverride, forHTTPHeaderField: "Authorization") }
            if !bodyText.isEmpty { req.httpBody = bodyText.data(using: .utf8) }
            if delaySeconds > 0 { try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000)) }
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let http = resp as? HTTPURLResponse
                var out = "HTTP \(http?.statusCode ?? 0)\n"
                if let headers = http?.allHeaderFields {
                    for (k, v) in headers { out += "\(k): \(v)\n" }
                }
                out += "\n" + String(String(data: data, encoding: .utf8) ?? "<bukan teks, \(data.count) byte>").prefix(50_000)
                responseText = out
            } catch {
                responseText = "Gagal: " + error.localizedDescription
            }
            sending = false
        }
    }
}

// MARK: - Statistik rekaman (port RecordingStatsView iOS)

private struct NativeForensicStatsView: View {
    var allEvents: [String: [ForensicEvent]]
    @Environment(\.dismiss) private var dismiss

    private var events: [ForensicEvent] { allEvents.values.flatMap { $0 } }
    private var hosts: [(String, Int)] {
        allEvents.map { ($0.key, $0.value.count) }.sorted { $0.1 > $1.1 }
    }
    private var slowest: [ForensicEvent] {
        events.filter { $0.kind == .request && $0.durationMs > 0 }.sorted { $0.durationMs > $1.durationMs }
    }
    private var largest: [ForensicEvent] {
        events.filter { !$0.resBody.isEmpty }.sorted { $0.resBody.count > $1.resBody.count }
    }
    private var repeated: [(String, Int)] {
        let reqs = events.filter { $0.kind == .request }
        let grouped = Dictionary(grouping: reqs, by: { $0.method.uppercased() + " " + $0.url })
        return grouped.map { ($0.key, $0.value.count) }.filter { $0.1 >= 3 }.sorted { $0.1 > $1.1 }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Total") {
                    statRow("Situs", "\(allEvents.count)")
                    statRow("Event", "\(events.count)")
                    statRow("Request", "\(events.filter { $0.kind == .request }.count)")
                    statRow("Token", "\(events.flatMap { $0.tokens }.count)")
                    statRow("HMAC", "\(events.filter { $0.kind == .hmac }.count)")
                    statRow("Media", "\(events.filter { $0.isMedia || $0.m3u8 != nil }.count)")
                    statRow("WebSocket", "\(events.filter { $0.kind == .ws }.count)")
                    statRow("DRM", "\(events.filter { $0.kind == .drm }.count)")
                    statRow("Eval", "\(events.filter { $0.kind == .eval }.count)")
                    statRow("WASM", "\(events.filter { $0.kind == .wasm }.count)")
                }
                if !hosts.isEmpty {
                    Section("Situs terbanyak") {
                        ForEach(Array(hosts.prefix(10)), id: \.0) { h in
                            statRow(h.0, "\(h.1) event")
                        }
                    }
                }
                if !slowest.isEmpty {
                    Section("Request paling lambat") {
                        ForEach(Array(slowest.prefix(10))) { e in
                            HStack(spacing: 6) {
                                Text("\(e.durationMs) ms").font(.caption2).frame(width: 64, alignment: .trailing)
                                Text(e.method).font(.caption2).bold()
                                Text(e.url).font(.caption2).lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                }
                if !largest.isEmpty {
                    Section("Body jawaban terbesar") {
                        ForEach(Array(largest.prefix(10))) { e in
                            HStack(spacing: 6) {
                                Text("\(e.resBody.count / 1024) KB").font(.caption2).frame(width: 64, alignment: .trailing)
                                Text(e.url).font(.caption2).lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                }
                if !repeated.isEmpty {
                    Section("Request identik berulang (≥3x)") {
                        ForEach(repeated, id: \.0) { ep, c in
                            HStack {
                                Text(ep).font(.caption2).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text("\(c)x").font(.caption2).bold()
                            }
                        }
                    }
                }
            }
            .navigationTitle("Statistik Rekaman")
            .toolbar { ToolbarItem(placement: .primaryAction) { Button("Selesai") { dismiss() } } }
        }
        .frame(minWidth: 600, minHeight: 520)
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.caption)
            Spacer()
            Text(value).font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Bandingkan baseline (port ForensicDiffView iOS)

struct NativeForensicDiffView: View {
    var diff: ForensicDiff
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if diff.isEmpty {
                    ContentUnavailableView(
                        "Tidak ada perubahan",
                        systemImage: "checkmark.circle",
                        description: Text("Baseline dan rekaman saat ini sama."))
                } else {
                    List {
                        diffSection(title: "Endpoint baru", items: diff.endpointsAdded, color: .green)
                        diffSection(title: "Endpoint hilang", items: diff.endpointsRemoved, color: .red)
                        diffSection(title: "Token baru", items: diff.tokensAdded, color: .green)
                        diffSection(title: "Cookie baru", items: diff.cookiesAdded, color: .green)
                        diffSection(title: "HMAC baru", items: diff.hmacAdded, color: .green)
                        diffSection(title: "Header baru", items: diff.headersAdded, color: .green)
                        diffSection(title: "Header hilang", items: diff.headersRemoved, color: .red)
                        diffSection(title: "Header berubah nilainya (nama saja)", items: diff.headersChanged, color: .orange)
                        diffSection(title: "Body berubah (hash berbeda)", items: diff.bodiesChanged, color: .orange)
                    }
                }
            }
            .navigationTitle("Bandingkan Baseline")
            .toolbar { ToolbarItem(placement: .primaryAction) { Button("Selesai") { dismiss() } } }
        }
        .frame(minWidth: 600, minHeight: 500)
    }

    @ViewBuilder
    private func diffSection(title: String, items: [String], color: Color) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items, id: \.self) { Text($0).font(.caption).foregroundStyle(color) }
            }
        }
    }
}

// MARK: - Editor aturan intercept / breakpoint

private struct NativeInterceptRulesView: View {
    var store: NativeForensicsStore
    var page: CefPage?
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var newMatch = ""
    @State private var newMode: InterceptMode = .intercept
    @State private var newAction: InterceptAction = .block
    @State private var newValue = ""
    @State private var newHeader = ""
    @State private var pendingDeleteRule: InterceptRule?

    var body: some View {
        NavigationStack {
            Form {
                Section("Aturan aktif") {
                    if store.interceptRules.isEmpty {
                        Text("Belum ada aturan.").foregroundStyle(.secondary)
                    }
                    ForEach(store.interceptRules) { rule in
                        HStack(spacing: 8) {
                            Toggle(isOn: enabledBinding(for: rule)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(rule.name.isEmpty ? rule.match : rule.name).font(.caption).bold()
                                    Text(rule.match).font(.caption2).foregroundStyle(.secondary)
                                    Text("\(rule.modeLabel) · \(rule.actionLabel)" + (rule.value.isEmpty ? "" : " · \(rule.value)"))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            Button(role: .destructive) { pendingDeleteRule = rule } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                            .confirmationDialog("Hapus aturan ini?", isPresented: Binding(get: { pendingDeleteRule != nil }, set: { if !$0 { pendingDeleteRule = nil } }), presenting: pendingDeleteRule) { rule in
                                Button("Hapus", role: .destructive) { delete(rule) }
                                Button("Batal", role: .cancel) {}
                            } message: { rule in
                                Text("Aturan \"\(rule.name.isEmpty ? rule.match : rule.name)\" akan dihapus dan berhenti berlaku untuk request yang cocok.")
                            }
                        }
                    }
                }
                Section("Tambah aturan") {
                    TextField("Nama (opsional)", text: $newName)
                    TextField("Cocokkan URL (substring)", text: $newMatch)
                    Picker("Mode", selection: $newMode) {
                        ForEach(InterceptMode.allCases, id: \.self) { Text($0 == .intercept ? "Intercept" : "Breakpoint").tag($0) }
                    }
                    Picker("Aksi", selection: $newAction) {
                        ForEach(InterceptAction.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    TextField("Nilai (URL pengganti / body / status)", text: $newValue)
                    TextField("Header (untuk tambahHeader: \"Kunci: Nilai\")", text: $newHeader)
                    Button("Tambah aturan") { add() }.disabled(newMatch.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Section {
                    Text("Aturan intercept jalan diam-diam di tiap request yang cocok; breakpoint menahan request sampai kamu melepasnya di banner atas. replaceResponse hanya berlaku untuk fetch (XHR tidak bisa ganti respons).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Intercept & Breakpoint")
            .toolbar { ToolbarItem(placement: .primaryAction) { Button("Selesai") { dismiss() } } }
        }
        .frame(minWidth: 640, minHeight: 540)
    }

    private func enabledBinding(for rule: InterceptRule) -> Binding<Bool> {
        Binding(
            get: { rule.enabled },
            set: { v in
                if let i = store.interceptRules.firstIndex(where: { $0.id == rule.id }) {
                    store.interceptRules[i].enabled = v
                    store.saveInterceptRules()
                    store.applyInterceptRules(to: page)
                }
            })
    }

    private func delete(_ rule: InterceptRule) {
        store.interceptRules.removeAll { $0.id == rule.id }
        store.saveInterceptRules()
        store.applyInterceptRules(to: page)
    }

    private func add() {
        let rule = InterceptRule(name: newName, match: newMatch, mode: newMode, action: newAction, value: newValue, header: newHeader, enabled: true)
        store.interceptRules.append(rule)
        store.saveInterceptRules()
        store.applyInterceptRules(to: page)
        newName = ""; newMatch = ""; newValue = ""; newHeader = ""
    }
}

// MARK: - Pindai halaman (port scan* iOS)

private struct NativeForensicScansView: View {
    var store: NativeForensicsStore
    var page: CefPage?
    @Environment(\.dismiss) private var dismiss
    @State private var secrets: [SecretFinding]?
    @State private var sinks: [SinkFinding]?
    @State private var drm: NativeForensicsStore.DrmScanResult?
    @State private var fingerprint: NativeForensicsStore.FingerprintResult?
    @State private var eme: NativeForensicsStore.EmeScanResult?
    @State private var swEme: [NativeForensicsStore.EmeScanResult.Finding]?
    @State private var scanning: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if page == nil {
                        Text("Tidak ada tab aktif.").foregroundStyle(.secondary)
                    } else {
                        Text("Pindai halaman tab aktif: script inline + eksternal diunduh dan diperiksa. Cookie halaman hanya dikirim ke host yang sama (dan hanya cookie non-HttpOnly yang bisa dibaca — lihat batasan di laporan slice).")
                            .font(.caption).foregroundStyle(.secondary)
                        scanButton("Pindai secret hardcode", key: "secret") {
                            secrets = await store.scanSecrets(page: page!)
                        }
                        if let secrets {
                            scanSection(title: "Secret (\(secrets.count))") {
                                if secrets.isEmpty { Text("Tidak ada secret terdeteksi.").font(.caption).foregroundStyle(.secondary) }
                                ForEach(secrets) { f in
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(f.severity).font(.caption2).bold().foregroundStyle(f.severity == "high" ? .red : .orange)
                                            Text(f.pattern).font(.caption).bold()
                                            Text("\(f.file):\(f.line)").font(.caption2).foregroundStyle(.secondary)
                                        }
                                        Text(f.value).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                        if !f.context.isEmpty { Text(f.context).font(.caption2).foregroundStyle(.secondary) }
                                    }
                                }
                            }
                        }
                        scanButton("Pindai sink XSS", key: "sink") {
                            sinks = await store.scanSinks(page: page!)
                        }
                        if let sinks {
                            scanSection(title: "Sink XSS (\(sinks.count))") {
                                if sinks.isEmpty { Text("Tidak ada sink terdeteksi.").font(.caption).foregroundStyle(.secondary) }
                                ForEach(sinks) { f in
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(f.kind).font(.caption).bold()
                                            Text("\(f.file):\(f.line)").font(.caption2).foregroundStyle(.secondary)
                                        }
                                        Text(f.snippet).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                    }
                                }
                            }
                        }
                        scanButton("Pindai DRM", key: "drm") {
                            drm = await store.scanDRM(page: page!)
                        }
                        if let drm {
                            scanSection(title: "DRM (\(drm.videos.count) video)") {
                                if drm.videos.isEmpty { Text("Tidak ada elemen <video>/<audio> di halaman.").font(.caption).foregroundStyle(.secondary) }
                                ForEach(Array(drm.videos.enumerated()), id: \.offset) { _, v in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(v.src).font(.caption).lineLimit(1).truncationMode(.middle)
                                        Text("keySystem: \(v.keySystem.isEmpty ? "-" : v.keySystem) · mediaKeys: \(v.hasMediaKeys ? "ya" : "tidak")")
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                if !drm.support.isEmpty {
                                    Text("Dukungan browser:").font(.caption).bold().padding(.top, 4)
                                    ForEach(drm.support.keys.sorted(), id: \.self) { k in
                                        Text("\(k): \(drm.support[k] == true ? "ya" : "tidak")").font(.caption2)
                                    }
                                }
                            }
                        }
                        scanButton("Pindai fingerprint", key: "fp") {
                            fingerprint = await store.scanFingerprint(page: page!)
                        }
                        if let fingerprint {
                            scanSection(title: "Fingerprint") {
                                fpRow("User-Agent", fingerprint.userAgent)
                                fpRow("Bahasa", fingerprint.language + " (" + fingerprint.languages + ")")
                                fpRow("Platform", fingerprint.platform)
                                fpRow("Layar", fingerprint.screen)
                                fpRow("Zona waktu", fingerprint.timezone + " (offset \(fingerprint.timezoneOffset))")
                                fpRow("Canvas hash", fingerprint.canvasHash)
                                fpRow("WebGL renderer", fingerprint.webglRenderer)
                                fpRow("WebGL vendor", fingerprint.webglVendor)
                                fpRow("Font terdeteksi", fingerprint.fonts)
                            }
                        }
                        scanButton("Pindai EME", key: "eme") {
                            eme = await store.scanEME(page: page!)
                        }
                        if let eme {
                            scanSection(title: "EME (\(eme.found.count))") {
                                if eme.found.isEmpty { Text("Tidak ada jejak EME di halaman.").font(.caption).foregroundStyle(.secondary) }
                                ForEach(Array(eme.found.enumerated()), id: \.offset) { _, f in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(f.system).font(.caption).bold()
                                        Text(f.source).font(.caption2).foregroundStyle(.secondary)
                                        Text(f.snippet).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                    }
                                }
                            }
                        }
                        scanButton("Pindai EME di service worker", key: "sweme") {
                            swEme = await store.scanServiceWorkerEME(page: page!)
                        }
                        if let swEme {
                            scanSection(title: "EME service worker (\(swEme.count))") {
                                if swEme.isEmpty { Text("Tidak ada service worker / tidak ada jejak EME di dalamnya.").font(.caption).foregroundStyle(.secondary) }
                                ForEach(Array(swEme.enumerated()), id: \.offset) { _, f in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(f.system).font(.caption).bold()
                                        Text(f.source).font(.caption2).foregroundStyle(.secondary)
                                        Text(f.snippet).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Pindai Halaman")
            .toolbar { ToolbarItem(placement: .primaryAction) { Button("Selesai") { dismiss() } } }
        }
        .frame(minWidth: 720, minHeight: 580)
    }

    private func scanButton(_ title: String, key: String, run: @escaping () async -> Void) -> some View {
        Button(scanning == key ? "Memindai…" : title) {
            scanning = key
            Task { await run(); scanning = nil }
        }
        .disabled(scanning != nil || page == nil)
        .buttonStyle(.bordered)
    }

    private func scanSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fpRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label + ":").font(.caption).bold().frame(width: 120, alignment: .leading)
            Text(value.isEmpty ? "-" : value).font(.caption).textSelection(.enabled)
        }
    }
}

// MARK: - Editor breakpoint (ubah request yang tertahan)

private struct NativeBreakpointSheet: View {
    var event: ForensicEvent
    var store: NativeForensicsStore
    var page: CefPage?
    @Environment(\.dismiss) private var dismiss
    @State private var newURL: String
    @State private var newHeaders: String
    @State private var newBody: String

    init(event: ForensicEvent, store: NativeForensicsStore, page: CefPage?) {
        self.event = event
        self.store = store
        self.page = page
        _newURL = State(initialValue: event.url)
        _newHeaders = State(initialValue: event.reqHeaders.map { $0.key + ": " + $0.value }.sorted().joined(separator: "\n"))
        _newBody = State(initialValue: event.reqBody)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                Text("Request ditahan breakpoint: \(event.method) \(event.url)")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("URL baru", text: $newURL).textFieldStyle(.roundedBorder)
                Text("Header baru (satu per baris, \"Kunci: Nilai\" — kosongkan = pakai header asli):").font(.caption).bold()
                TextEditor(text: $newHeaders).font(.system(.caption, design: .monospaced)).frame(height: 100)
                    .border(Color(nsColor: .separatorColor))
                Text("Body baru:").font(.caption).bold()
                TextEditor(text: $newBody).font(.system(.caption, design: .monospaced)).frame(height: 100)
                    .border(Color(nsColor: .separatorColor))
                HStack(spacing: 8) {
                    Button("Lanjutkan (diubah)") {
                        store.resolveBreakpoint(event, action: "modify", newURL: newURL, newHeaders: parseHeaders(newHeaders), newBody: newBody, page: page)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Lanjutkan (asli)") {
                        store.resolveBreakpoint(event, action: "continue", newURL: nil, newHeaders: nil, newBody: nil, page: page)
                        dismiss()
                    }
                    Button("Batalkan request", role: .destructive) {
                        store.resolveBreakpoint(event, action: "cancel", newURL: nil, newHeaders: nil, newBody: nil, page: page)
                        dismiss()
                    }
                }
                Spacer()
            }
            .padding()
            .navigationTitle("Breakpoint")
            .toolbar { ToolbarItem(placement: .primaryAction) { Button("Tutup") { dismiss() } } }
        }
        .frame(minWidth: 640, minHeight: 520)
    }

    private func parseHeaders(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            out[String(parts[0]).trimmingCharacters(in: .whitespaces)] = String(parts[1]).trimmingCharacters(in: .whitespaces)
        }
        return out
    }
}
