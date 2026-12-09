import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - v1.2.52: ringkasan agregat teredaksi + view fitur forensik baru

extension WebForensics {
    /// Agregat untuk ringkasan AI (R2-10): endpoint, method, status,
    /// nama token, algo HMAC, host pelacak, dan waktu — TIDAK PERNAH
    /// nilai mentah header/body/token/cookie.
    static func redactedAggregateSummary(host: String, events: [ForensicEvent]) -> String {
        var lines: [String] = []
        lines.append("Host: " + host)
        lines.append("Total event: \(events.count)")
        var byKind: [String: Int] = [:]
        for e in events { byKind[e.kind.rawValue, default: 0] += 1 }
        lines.append("Per jenis: " + byKind.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
        let reqs = events.filter { $0.kind == .request }
        if !reqs.isEmpty {
            var methods: [String: Int] = [:]
            var statuses: [String: Int] = [:]
            for e in reqs {
                if !e.method.isEmpty { methods[e.method.uppercased(), default: 0] += 1 }
                if e.status > 0 { statuses["\(e.status / 100)xx", default: 0] += 1 }
            }
            lines.append("Request: \(reqs.count) · method: " + methods.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ") + " · status: " + statuses.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
            var endpoints: [String: Int] = [:]
            for e in reqs {
                let u = URL(string: e.url)
                endpoints[e.method + " " + (u?.host ?? "") + (u?.path ?? ""), default: 0] += 1
            }
            lines.append("Endpoint tersering:")
            for (k, v) in endpoints.sorted { $0.value > $1.value }.prefix(10) { lines.append("  \(k) (x\(v))") }
            let slowest = reqs.sorted { $0.durationMs > $1.durationMs }.prefix(5)
            if !slowest.isEmpty {
                lines.append("Terlambat:")
                for e in slowest {
                    let u = URL(string: e.url)
                    lines.append("  \(e.method) \(u?.host ?? "")\(u?.path ?? "") — \(e.durationMs) ms")
                }
            }
        }
        let toks = events.flatMap { $0.tokens }
        if !toks.isEmpty {
            lines.append("Token (jenis + lokasi + nama saja, nilai TIDAK disertakan):")
            for t in toks.prefix(20) { lines.append("  \(t.kind) · \(t.location) · \(t.name)") }
        }
        let algos = Array(Set(events.filter { $0.kind == .hmac }.map { $0.algo }.filter { !$0.isEmpty })).sorted()
        if !algos.isEmpty { lines.append("Algo HMAC: " + algos.joined(separator: ", ")) }
        let ops = Array(Set(events.filter { $0.isGraphQL }.map { $0.gqlOperation }.filter { !$0.isEmpty })).sorted()
        if !ops.isEmpty { lines.append("Operasi GraphQL: " + ops.joined(separator: ", ")) }
        var trackerHosts: [String: Int] = [:]
        for e in reqs {
            if let h = URL(string: e.url)?.host, h != host { trackerHosts[h, default: 0] += 1 }
        }
        if !trackerHosts.isEmpty {
            lines.append("Host pihak ketiga:")
            for (h, c) in trackerHosts.sorted { $0.value > $1.value }.prefix(10) { lines.append("  \(h) (x\(c))") }
        }
        let drmSystems = Array(Set(events.filter { $0.kind == .drm }.map { $0.drmSystem }.filter { !$0.isEmpty })).sorted()
        if !drmSystems.isEmpty { lines.append("Sistem DRM: " + drmSystems.joined(separator: ", ")) }
        return lines.joined(separator: "\n")
    }
}

/// Pohon JSON lipat (R2-6): kedalaman max 6, array max 50 item,
// string dipotong 200 karakter. Di samping teks mentah di detail.
struct JSONTreeView: View {
    var value: Any
    var label: String
    var depth: Int = 0

    var body: some View {
        if depth > 6 {
            Text(label + ": … (terlalu dalam)").font(.caption2).foregroundStyle(.secondary)
        } else if let dict = value as? [String: Any] {
            DisclosureGroup(label + " {\(dict.count)}") {
                ForEach(dict.keys.sorted(), id: \.self) { k in
                    JSONTreeView(value: dict[k] as Any, label: k, depth: depth + 1)
                }
            }
            .font(.caption)
        } else if let arr = value as? [Any] {
            DisclosureGroup("\(label) [\(arr.count)]") {
                ForEach(Array(arr.prefix(50).enumerated()), id: \.offset) { idx, v in
                    JSONTreeView(value: v, label: "[\(idx)]", depth: depth + 1)
                }
                if arr.count > 50 { Text("… \(arr.count - 50) item lagi").font(.caption2).foregroundStyle(.secondary) }
            }
            .font(.caption)
        } else {
            HStack(alignment: .top) {
                Text(label).font(.caption).bold()
                Text(jsonScalar(value)).font(.system(.caption, design: .monospaced)).lineLimit(2).textSelection(.enabled)
            }
        }
    }

    private func jsonScalar(_ v: Any) -> String {
        if v is NSNull { return "null" }
        if let s = v as? String { return "\"" + String(s.prefix(200)) + "\"" }
        return String(String(describing: v).prefix(200))
    }
}

/// Sesi rekaman bernama (item 10): arsip per host, hanya di memori.
/// Buka = lihat event sesi itu; impor = hanya-baca, replay dimatikan.
struct ForensicSessionsView: View {
    @ObservedObject var session: BrowserSession
    var host: String
    @Environment(\.dismiss) private var dismiss
    @State private var openSession: ForensicSession?
    @State private var renameSession: ForensicSession?
    @State private var renameText = ""
    @State private var deleteSession: ForensicSession?
    @State private var shareURL: URL?
    @State private var compareA: UUID?
    @State private var compareB: UUID?
    @State private var compareDiff: ForensicDiff?

    private var sessions: [ForensicSession] { session.forensicSessions[host] ?? [] }

    var body: some View {
        NavigationStack {
            List {
                Text("Sesi hanya tersimpan di memori dan hilang kalau app ditutup paksa (force-kill). Ekspor sesi yang penting sebelum menutup app.")
                    .font(.caption2).foregroundStyle(.secondary)
                if sessions.isEmpty {
                    Text("Belum ada sesi. Sesi dibuat otomatis setiap kali rekaman dihentikan.")
                        .foregroundStyle(.secondary)
                }
                ForEach(sessions) { s in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(s.name).font(.subheadline).bold()
                            if s.imported { Text("Impor HAR").font(.caption2).padding(.horizontal, 6).padding(.vertical, 2).background(Color.purple.opacity(0.2), in: Capsule()) }
                            Spacer()
                            Text("\(s.events.count) event").font(.caption).foregroundStyle(.secondary)
                        }
                        Text("Mulai " + timeString(s.startedAt)).font(.caption2).foregroundStyle(.secondary)
                        HStack {
                            Button("Buka") { openSession = s }
                            Button("Ganti nama") { renameSession = s; renameText = s.name }
                            Button("Ekspor JSON") { exportSession(s) }
                            Button("Bandingkan", role: .none) { pickForCompare(s) }
                            Button("Hapus", role: .destructive) { deleteSession = s }
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                    }
                }
                if compareA != nil || compareB != nil {
                    Section("Bandingkan dua sesi") {
                        Text("Pilih dua sesi lewat tombol Bandingkan. Sesi A: \(nameOf(compareA) ?? "—") · Sesi B: \(nameOf(compareB) ?? "—")")
                            .font(.caption)
                        Button("Hitung perbedaan") {
                            guard let a = sessions.first(where: { $0.id == compareA }),
                                  let b = sessions.first(where: { $0.id == compareB }) else { return }
                            compareDiff = ForensicDiff.compute(baseline: a.events, current: b.events)
                            ForensicCustodyLog.append(action: "compare", host: host, session: a.name + " vs " + b.name, eventCount: b.events.count)
                        }
                        .disabled(compareA == nil || compareB == nil || compareA == compareB)
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("Sesi rekaman — " + host)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
            .sheet(item: $openSession) { s in
                SessionEventsView(session: s, host: host)
            }
            .alert("Ganti nama sesi", isPresented: Binding(get: { renameSession != nil }, set: { if !$0 { renameSession = nil } })) {
                TextField("Nama sesi", text: $renameText)
                Button("Simpan") {
                    if let s = renameSession, !renameText.isEmpty,
                       var list = session.forensicSessions[host],
                       let idx = list.firstIndex(where: { $0.id == s.id }) {
                        list[idx].name = renameText
                        session.forensicSessions[host] = list
                    }
                    renameSession = nil
                }
                Button("Batal", role: .cancel) { renameSession = nil }
            }
            .alert("Hapus sesi ini?", isPresented: Binding(get: { deleteSession != nil }, set: { if !$0 { deleteSession = nil } })) {
                Button("Hapus", role: .destructive) {
                    if let s = deleteSession { session.deleteForensicSession(host: host, id: s.id) }
                    deleteSession = nil
                }
                Button("Batal", role: .cancel) { deleteSession = nil }
            }
            .sheet(isPresented: Binding(get: { compareDiff != nil }, set: { if !$0 { compareDiff = nil } })) {
                if let d = compareDiff { ForensicDiffView(diff: d) }
            }
            .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
                if let url = shareURL { ShareLink(item: url) { Label("Bagikan sesi", systemImage: "square.and.arrow.up") }.presentationDetents([.medium]) }
            }
        }
    }

    private func nameOf(_ id: UUID?) -> String? {
        guard let id else { return nil }
        return sessions.first(where: { $0.id == id })?.name
    }

    private func pickForCompare(_ s: ForensicSession) {
        if compareA == nil { compareA = s.id }
        else if compareB == nil && compareA != s.id { compareB = s.id }
        else { compareA = s.id; compareB = nil }
    }

    private func timeString(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }

    private func exportSession(_ s: ForensicSession) {
        struct Report: Codable {
            var page: String
            var startedAt: Date
            var exportedAt: Date
            var events: [ForensicEvent]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(Report(page: host, startedAt: s.startedAt, exportedAt: Date(), events: s.events)) else { return }
        let name = "Forensik-sesi-" + host.replacingOccurrences(of: ".", with: "-") + "-" + String(Int(s.startedAt.timeIntervalSince1970)) + ".json"
        let url = DownloadStore.downloadsDirectory().appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: DownloadStore.downloadsDirectory(), withIntermediateDirectories: true)
        try? data.write(to: url)
        ForensicCustodyLog.append(action: "export", host: host, session: s.name, eventCount: s.events.count)
        shareURL = url
    }
}

private struct SessionEventsView: View {
    var session: ForensicSession
    var host: String
    @Environment(\.dismiss) private var dismiss
    @State private var expanded: Set<UUID> = []

    var body: some View {
        NavigationStack {
            List {
                if session.imported {
                    Text("Sesi impor HAR: hanya-baca. Replay dimatikan untuk sesi impor.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                ForEach(session.events) { event in
                    DisclosureGroup(isExpanded: Binding(
                        get: { expanded.contains(event.id) },
                        set: { isOn in if isOn { expanded.insert(event.id) } else { expanded.remove(event.id) } }
                    )) {
                        ForensicDetailView(event: event, hostEvents: session.events)
                    } label: {
                        ForensicRowView(event: event)
                    }
                }
            }
            .navigationTitle(session.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

/// Rule rekam-otomatis per host (item 9): navigasi ke host yang cocok
/// memulai rekaman sendiri dengan pengaturan yang sedang aktif.
struct AutoRecordRulesView: View {
    @ObservedObject var session: BrowserSession
    @Environment(\.dismiss) private var dismiss
    @State private var newHost = ""

    var body: some View {
        NavigationStack {
            List {
                Text("Contoh: \"youtube.com\" cocok untuk m.youtube.com dan www.youtube.com. Rule yang aktif memulai rekaman otomatis saat tab aktif membuka host itu.")
                    .font(.caption2).foregroundStyle(.secondary)
                Section("Tambah rule") {
                    HStack {
                        TextField("Sub-teks host, mis. youtube.com", text: $newHost)
                            .autocapitalization(.none).autocorrectionDisabled()
                        Button("Tambah") {
                            let h = newHost.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !h.isEmpty else { return }
                            session.autoRecordRules.append(AutoRecordRule(host: h))
                            session.saveAutoRecordRules()
                            newHost = ""
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(newHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                Section("Rule") {
                    if session.autoRecordRules.isEmpty {
                        Text("Belum ada rule.").foregroundStyle(.secondary)
                    }
                    ForEach(session.autoRecordRules) { rule in
                        Toggle(rule.host, isOn: Binding(
                            get: { rule.enabled },
                            set: { newValue in
                                if let idx = session.autoRecordRules.firstIndex(where: { $0.id == rule.id }) {
                                    session.autoRecordRules[idx].enabled = newValue
                                    session.saveAutoRecordRules()
                                }
                            }))
                    }
                    .onDelete { idx in
                        session.autoRecordRules.remove(atOffsets: idx)
                        session.saveAutoRecordRules()
                    }
                }
            }
            .navigationTitle("Rekam-otomatis")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

/// Log chain-of-custody (R2-11): hanya-baca, append-only, di
/// Application Support (di luar folder berbagi). Tamper-evident,
/// bukan tamper-proof: file-nya masih bisa dihapus dari luar app.
struct CustodyLogView: View {
    @Environment(\.dismiss) private var dismiss
    private var entries: [String] { ForensicCustodyLog.entries() }

    var body: some View {
        NavigationStack {
            List {
                Text("Log ini mencatat mulai/berhenti/jeda/ekspor/hapus/impor/banding beserta host, nama sesi, model perangkat, versi app, dan jumlah event. Tidak bisa diedit/dihapus dari dalam app — tapi file-nya bisa dihapus dari luar app, jadi ini tamper-evident, bukan tamper-proof.")
                    .font(.caption2).foregroundStyle(.secondary)
                ShareLink(item: ForensicCustodyLog.fileURL) {
                    Label("Bagikan file log", systemImage: "square.and.arrow.up")
                }
                .font(.caption)
                if entries.isEmpty {
                    Text("Belum ada entri.").foregroundStyle(.secondary)
                }
                ForEach(entries, id: \.self) { line in
                    Text(line).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                }
            }
            .navigationTitle("Chain-of-custody")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

/// Bandingkan dua event (R2-5): header diff (nilai disamarkan) +
/// perbedaan baris body sederhana + ringkasan hash body.
struct CompareEventsView: View {
    var events: [ForensicEvent]
    var host: String
    @Environment(\.dismiss) private var dismiss
    @State private var firstID: UUID?
    @State private var secondID: UUID?
    @State private var result: CompareEventsResult?

    private struct CompareEventsResult {
        var added: [String]
        var removed: [String]
        var changed: [String]
        var onlyA: [String]
        var onlyB: [String]
        var hashA: String
        var hashB: String
    }

    private func title(_ e: ForensicEvent) -> String {
        let u = URL(string: e.url)
        let tf = DateFormatter()
        tf.dateFormat = "HH:mm:ss"
        return (e.method.isEmpty ? e.kind.rawValue : e.method) + " " + (u?.host ?? "") + (u?.path ?? "") + " · " + tf.string(from: e.time)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Event pertama") {
                    Picker("Pertama", selection: $firstID) {
                        Text("Pilih…").tag(nil as UUID?)
                        ForEach(events) { e in Text(title(e)).tag(e.id as UUID?) }
                    }
                    .pickerStyle(.menu)
                }
                Section("Event kedua") {
                    Picker("Kedua", selection: $secondID) {
                        Text("Pilih…").tag(nil as UUID?)
                        ForEach(events) { e in Text(title(e)).tag(e.id as UUID?) }
                    }
                    .pickerStyle(.menu)
                }
                Button("Bandingkan") {
                    guard let a = events.first(where: { $0.id == firstID }),
                          let b = events.first(where: { $0.id == secondID }) else { return }
                    result = compute(a: a, b: b)
                    ForensicCustodyLog.append(action: "compare", host: host, session: "dua event", eventCount: 2)
                }
                .buttonStyle(.borderedProminent)
                .disabled(firstID == nil || secondID == nil || firstID == secondID)
                if let r = result {
                    Section("Header — ditambah") {
                        if r.added.isEmpty { Text("(tidak ada)").foregroundStyle(.secondary) }
                        ForEach(r.added, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }
                    Section("Header — hilang") {
                        if r.removed.isEmpty { Text("(tidak ada)").foregroundStyle(.secondary) }
                        ForEach(r.removed, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }
                    Section("Header — berubah (nilai disamarkan)") {
                        if r.changed.isEmpty { Text("(tidak ada)").foregroundStyle(.secondary) }
                        ForEach(r.changed, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }
                    Section("Body — ringkasan hash") {
                        Text("A: " + r.hashA).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                        Text("B: " + r.hashB).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                        Text(r.hashA == r.hashB ? "Body identik (hash sama)." : "Body berbeda (hash tidak sama).").font(.caption)
                    }
                    Section("Baris hanya di A (maks 40)") {
                        if r.onlyA.isEmpty { Text("(tidak ada)").foregroundStyle(.secondary) }
                        ForEach(r.onlyA, id: \.self) { Text($0).font(.system(.caption2, design: .monospaced)).textSelection(.enabled) }
                    }
                    Section("Baris hanya di B (maks 40)") {
                        if r.onlyB.isEmpty { Text("(tidak ada)").foregroundStyle(.secondary) }
                        ForEach(r.onlyB, id: \.self) { Text($0).font(.system(.caption2, design: .monospaced)).textSelection(.enabled) }
                    }
                    Text("Perbandingan baris ini sederhana (himpunan baris, bukan diff LCS penuh).")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Bandingkan dua event")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }

    private func compute(a: ForensicEvent, b: ForensicEvent) -> CompareEventsResult {
        func headers(_ e: ForensicEvent) -> [String: String] {
            var out: [String: String] = [:]
            for (k, v) in e.reqHeaders { out["req." + k.lowercased()] = v }
            for (k, v) in e.resHeaders { out["res." + k.lowercased()] = v }
            return out
        }
        let ha = headers(a), hb = headers(b)
        let added = hb.keys.filter { ha[$0] == nil }.sorted()
        let removed = ha.keys.filter { hb[$0] == nil }.sorted()
        let changed = ha.keys.filter { hb[$0] != nil && hb[$0] != ha[$0] }.sorted().map { $0 + " (nilai berubah)" }
        let bodyA = (a.reqBody + "\n" + a.resBody)
        let bodyB = (b.reqBody + "\n" + b.resBody)
        let linesA = Set(bodyA.components(separatedBy: "\n"))
        let linesB = Set(bodyB.components(separatedBy: "\n"))
        let onlyA = Array(linesA.subtracting(linesB)).filter { !$0.isEmpty }.sorted().prefix(40).map { String($0.prefix(200)) }
        let onlyB = Array(linesB.subtracting(linesA)).filter { !$0.isEmpty }.sorted().prefix(40).map { String($0.prefix(200)) }
        return CompareEventsResult(
            added: added, removed: removed, changed: changed,
            onlyA: Array(onlyA), onlyB: Array(onlyB),
            hashA: ForensicDiff.hashBody(bodyA), hashB: ForensicDiff.hashBody(bodyB))
    }
}

/// Ringkasan AI (R2-10): HANYA agregat teredaksi yang dikirim ke AI —
/// tidak pernah header/body/token/cookie mentah. Disclaimer di sheet.
struct ForensicAISummaryView: View {
    var session: BrowserSession
    var host: String
    var events: [ForensicEvent]
    @EnvironmentObject private var store: DownloadStore
    @Environment(\.dismiss) private var dismiss
    @State private var summary = ""
    @State private var loading = false
    @State private var errorText = ""
    @State private var task: Task<Void, Never>?

    private var aggregate: String { WebForensics.redactedAggregateSummary(host: host, events: events) }

    var body: some View {
        NavigationStack {
            List {
                Section("Disclaimer") {
                    Text("Yang dikirim ke AI hanya agregat teredaksi di bawah: endpoint, method, kelas status, nama/jenis token, algo HMAC, host pihak ketiga, dan waktu. Nilai mentah header/body/token/cookie TIDAK PERNAH dikirim.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Section("Agregat teredaksi yang akan dikirim") {
                    Text(aggregate).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
                Section("Ringkasan AI") {
                    if loading {
                        ProgressView("Meminta ringkasan…")
                        Button("Berhenti") { task?.cancel(); loading = false }
                    } else if !errorText.isEmpty {
                        Text(errorText).font(.caption).foregroundStyle(.red)
                    } else if summary.isEmpty {
                        Text("Belum ada ringkasan. Ketuk tombol di bawah.").foregroundStyle(.secondary)
                    } else {
                        Text(summary).font(.subheadline).textSelection(.enabled)
                    }
                    Button("Minta ringkasan AI") { requestSummary() }
                        .buttonStyle(.borderedProminent)
                        .disabled(loading)
                }
            }
            .navigationTitle("Ringkasan AI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }

    private func requestSummary() {
        let provider = AIProvider(rawValue: store.browserSettings.aiProvider) ?? .custom
        var model = store.browserSettings.aiModels[provider.rawValue] ?? provider.defaultModel
        if provider == .balitech, model == "deepseek-v4.1-flash" { model = "bt/deepseek-v4.1-flash" }
        if provider == .gemini, model == "gemini-2.0-flash" { model = "gemini-3.8-flash" }
        if provider == .chatgpt, model == "gpt-4o-mini" { model = "gpt-6-luna" }
        if provider == .claude, model == "claude-3-5-haiku-20241022" { model = "claude-haiku-4-5" }
        let apiKey = KeychainHelper.load(account: provider.rawValue) ?? ""
        guard !apiKey.isEmpty else {
            errorText = "Belum ada kunci API untuk \(provider.displayName). Atur dulu di tab AI."
            return
        }
        errorText = ""
        summary = ""
        loading = true
        let prompt = "Ringkas rekaman forensik web berikut (agregat teredaksi — tanpa nilai mentah). Jawab dalam Bahasa Indonesia, singkat. Fokus: pola mencurigakan (pelacak, token, HMAC, DRM, request berulang/lambat) dan saran pemeriksaan lanjutan. Jangan menebak nilai token/header/body.\n\n" + aggregate
        task = AIClient.askChat(
            provider: provider, model: model, apiKey: apiKey, endpoint: store.browserSettings.aiCustomEndpoint,
            messages: [(role: "user", text: prompt)],
            systemPrompt: "Kamu meringkas rekaman forensik web. Jawab hanya dari agregat yang diberikan; jangan mengarang detail.",
            onToken: { tok in summary += tok },
            onDone: { err in
                loading = false
                if let err, !err.isEmpty { errorText = err }
            },
            onUsage: nil)
    }
}
