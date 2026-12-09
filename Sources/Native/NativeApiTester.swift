import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - API Tester native (slice 4)
//
// Versi ringkas Sources/Tools/ApiTester.swift (iOS) yang ditulis ulang
// untuk Mac native — bukan port baris-per-baris: file iOS itu bergantung
// pada MJRSecrets (Keychain) + DownloadStore (mailbox agent), dua-duanya
// tidak ada di target native tanpa menyeret Models.swift.
// Yang ada di sini: method + URL + header + body + auth, kirim via
// URLSession, tampilkan status/waktu/header/body (JSON dirapikan bila
// bisa), riwayat 20 request terakhir di UserDefaults.
// Yang TIDAK ikut: token auth TIDAK disimpan (hanya di memori selama app
// jalan — masukkan ulang tiap buka app), dan tidak ada integrasi mode agen
// AI (butuh DownloadStore — sisa slice 3).
//
// PARITAS YANG DISENGAJA (audit v1.2.46 M8 — didokumentasikan, bukan
// disatukan; penyatuan butuh Keychain + DownloadStore di target native):
// - Auth: iOS menyimpan rahasia di Keychain; native hanya memori.
// - Cookie: iOS punya toggle kirim/terima (default ON, shared jar);
//   native selalu memakai URLSession.shared = perilaku default iOS.
// - Riwayat: iOS menyimpan request + respons terakhir per request;
//   native menyimpan 20 request terakhir TANPA auth di UserDefaults.
// - Agen AI: iOS bisa membaca/mengirim request tersimpan; native tidak.

struct NativeApiTesterView: View {
    @State private var method = NativeApiMethod.get
    @State private var urlText = "https://"
    @State private var headers: [NativeApiHeader] = []
    @State private var bodyText = ""
    @State private var authKind = NativeApiAuthKind.none
    @State private var bearerToken = ""
    @State private var basicUser = ""
    @State private var basicPassword = ""
    @State private var sending = false
    @State private var response: NativeApiResponse?
    @State private var errorText: String?
    @State private var history: [NativeApiHistoryEntry] = []
    @State private var selectedHistoryID: UUID?
    @State private var newHeaderKey = ""
    @State private var newHeaderValue = ""

    var body: some View {
        NavigationSplitView {
            List(selection: $selectedHistoryID) {
                Section("Riwayat") {
                    if history.isEmpty {
                        Text("Belum ada request.").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(history) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(entry.method.rawValue) \(entry.url)").font(.subheadline).lineLimit(1)
                            Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(entry.id)
                    }
                    .onDelete { offsets in
                        history.remove(atOffsets: offsets)
                        saveHistory()
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("API Tester")
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    requestSection
                    headersSection
                    bodySection
                    authSection
                    if sending {
                        ProgressView("Mengirim…")
                    }
                    if let errorText {
                        Text(errorText).font(.caption).foregroundStyle(.red)
                    }
                    if let response {
                        responseSection(response)
                    }
                }
                .padding(16)
            }
            .navigationTitle("API Tester")
        }
        .frame(minWidth: 900, minHeight: 600)
        .onAppear { loadHistory() }
        .onChange(of: selectedHistoryID) { _, newID in
            guard let id = newID, let entry = history.first(where: { $0.id == id }) else { return }
            method = entry.method
            urlText = entry.url
            headers = entry.headers
            bodyText = entry.body
        }
    }

    private var requestSection: some View {
        GroupBox("Request") {
            HStack(spacing: 8) {
                Picker("Method", selection: $method) {
                    ForEach(NativeApiMethod.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.menu)
                .frame(width: 110)
                TextField("https://api.contoh.com/v1/...", text: $urlText)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                Button("Kirim") { send() }
                    .buttonStyle(.borderedProminent)
                    .disabled(sending || urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private var headersSection: some View {
        GroupBox("Header") {
            ForEach(headers) { header in
                HStack {
                    Text(header.key).font(.system(.body, design: .monospaced))
                    Text(header.value).font(.system(.body, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button { headers.removeAll { $0.id == header.id } } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack {
                TextField("Nama", text: $newHeaderKey).textFieldStyle(.roundedBorder)
                TextField("Nilai", text: $newHeaderValue).textFieldStyle(.roundedBorder)
                Button("Tambah") {
                    let key = newHeaderKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !key.isEmpty else { return }
                    headers.append(NativeApiHeader(key: key, value: newHeaderValue))
                    newHeaderKey = ""
                    newHeaderValue = ""
                }
                .disabled(newHeaderKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private var bodySection: some View {
        GroupBox("Body") {
            TextEditor(text: $bodyText)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 120)
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.nativeBorder, lineWidth: 1))
            Text("Dikirim apa adanya sebagai body request (biasanya JSON). Kosong = tanpa body.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var authSection: some View {
        GroupBox("Auth") {
            Picker("Jenis", selection: $authKind) {
                ForEach(NativeApiAuthKind.allCases, id: \.self) { Text($0.label) }
            }
            .pickerStyle(.segmented)
            switch authKind {
            case .none:
                Text("Tanpa header Authorization.").font(.caption).foregroundStyle(.secondary)
            case .bearer:
                SecureField("Token bearer", text: $bearerToken)
                    .textFieldStyle(.roundedBorder)
                Text("Token hanya di memori selama app jalan — tidak disimpan ke riwayat maupun ke disk.")
                    .font(.caption).foregroundStyle(.secondary)
            case .basic:
                TextField("Username", text: $basicUser).textFieldStyle(.roundedBorder)
                SecureField("Password", text: $basicPassword).textFieldStyle(.roundedBorder)
                Text("Kredensial hanya di memori selama app jalan — tidak disimpan.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func responseSection(_ response: NativeApiResponse) -> some View {
        GroupBox("Respons — \(response.statusCode) (\(String(format: "%.2f", response.durationSeconds)) dtk)") {
            HStack {
                Text("Status \(response.statusCode)").font(.subheadline).fontWeight(.semibold)
                    .foregroundStyle((200..<300).contains(response.statusCode) ? .green : .red)
                Spacer()
                Button("Salin body") { NativePasteboard.copy(response.bodyText) }
                Button("Simpan body…") { saveBody(response.bodyText) }
            }
            if !response.headers.isEmpty {
                DisclosureGroup("Header respons (\(response.headers.count))") {
                    ForEach(response.headers) { header in
                        HStack(alignment: .top) {
                            Text(header.key).font(.system(.caption, design: .monospaced))
                            Text(header.value).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            ScrollView {
                Text(response.prettyBody)
                    .font(.system(.body, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .frame(minHeight: 160, maxHeight: 400)
            .background(Color.nativeSurface, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: - Kirim

    private func send() {
        let raw = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw), url.scheme == "http" || url.scheme == "https" else {
            errorText = "URL tidak valid (harus http/https)."
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = method.rawValue
        request.timeoutInterval = 30
        for header in headers where !header.key.isEmpty {
            request.setValue(header.value, forHTTPHeaderField: header.key)
        }
        switch authKind {
        case .none:
            break
        case .bearer:
            if !bearerToken.isEmpty {
                request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            }
        case .basic:
            let creds = "\(basicUser):\(basicPassword)"
            if let data = creds.data(using: .utf8) {
                request.setValue("Basic \(data.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }
        if !bodyText.isEmpty {
            request.httpBody = bodyText.data(using: .utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        sending = true
        errorText = nil
        response = nil
        let startedAt = Date()
        let sentMethod = method
        let sentURL = raw
        let sentHeaders = headers
        let sentBody = bodyText
        Task {
            do {
                let (data, urlResponse) = try await URLSession.shared.data(for: request)
                let http = urlResponse as? HTTPURLResponse
                let status = http?.statusCode ?? 0
                let respHeaders = (http?.allHeaderFields as? [String: String]) ?? [:]
                let bodyString = String(data: data, encoding: .utf8) ?? "(body bukan teks UTF-8, \(data.count) byte)"
                let elapsed = Date().timeIntervalSince(startedAt)
                await MainActor.run {
                    sending = false
                    response = NativeApiResponse(statusCode: status, durationSeconds: elapsed,
                        headers: respHeaders.map { NativeApiHeader(key: $0.key, value: $0.value) }.sorted { $0.key < $1.key },
                        bodyText: bodyString)
                    pushHistory(method: sentMethod, url: sentURL, headers: sentHeaders, body: sentBody)
                    NativeLog("[Tools] API \(sentMethod.rawValue) \(sentURL) -> \(status) (\(String(format: "%.2f", elapsed)) dtk)")
                }
            } catch {
                await MainActor.run {
                    sending = false
                    errorText = error.localizedDescription
                    NativeLog("[Tools] API \(sentMethod.rawValue) \(sentURL) gagal: \(error.localizedDescription)")
                }
            }
        }
    }

    private func saveBody(_ text: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "respons.txt"
        panel.allowedContentTypes = [.plainText]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - Riwayat (UserDefaults, tanpa auth)

    private var historyKey: String { "mjr-native-api-tester-history" }

    private func loadHistory() {
        guard let data = UserDefaults.standard.data(forKey: historyKey),
              let decoded = try? JSONDecoder().decode([NativeApiHistoryEntry].self, from: data) else { return }
        history = decoded
    }

    private func saveHistory() {
        guard let data = try? JSONEncoder().encode(history) else { return }
        UserDefaults.standard.set(data, forKey: historyKey)
    }

    private func pushHistory(method: NativeApiMethod, url: String, headers: [NativeApiHeader], body: String) {
        let entry = NativeApiHistoryEntry(method: method, url: url, headers: headers, body: body, date: Date())
        history.removeAll { $0.method == method && $0.url == url }
        history.insert(entry, at: 0)
        if history.count > 20 { history = Array(history.prefix(20)) }
        saveHistory()
    }
}

// MARK: - Model

enum NativeApiMethod: String, CaseIterable, Codable {
    case get = "GET", post = "POST", put = "PUT", patch = "PATCH", delete = "DELETE", head = "HEAD", options = "OPTIONS"
}

enum NativeApiAuthKind: String, CaseIterable {
    case none, bearer, basic
    var label: String {
        switch self {
        case .none: return "Tanpa auth"
        case .bearer: return "Bearer"
        case .basic: return "Basic"
        }
    }
}

struct NativeApiHeader: Identifiable, Codable, Equatable {
    var id = UUID()
    var key: String
    var value: String
}

struct NativeApiHistoryEntry: Identifiable, Codable {
    var id = UUID()
    var method: NativeApiMethod
    var url: String
    var headers: [NativeApiHeader]
    var body: String
    var date: Date
}

struct NativeApiResponse {
    var statusCode: Int
    var durationSeconds: Double
    var headers: [NativeApiHeader]
    var bodyText: String

    /// Body dirapikan kalau JSON valid, supaya mudah dibaca.
    var prettyBody: String {
        guard let data = bodyText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: pretty, encoding: .utf8) else {
            return bodyText
        }
        return text
    }
}
