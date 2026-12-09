import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Chat AI native (slice 4)
//
// Port ringkas Sources/Tools/AIChatView.swift (iOS, 2158 baris) ke Mac
// native. Yang dipakai lagi:
// - AIChatStore / AIChatSession / AIChatProject / AIChatMessage
//   (Sources/Tools/AIChatSessions.swift — Foundation + SwiftUI saja);
// - AIUsage (Sources/Tools/AIUsage.swift);
// - NativeAIClient (provider, Keychain, streaming chat/completions).
// Yang TIDAK ikut di slice ini (sisa, lihat laporan slice 4):
// - mode agen (butuh DownloadStore — tab/download/sesi browser);
// - suara (SpeechTranscriber, MisterAISpeaker) dan lampiran video
//   (frame sampler + transkrip AVFoundation/Speech);
// - Pustaka project, handoff dari Ask AI, dan render Markdown
//   (pesan tampil sebagai teks biasa, bisa diseleksi + disalin).
// Pengaturan disimpan di UserDefaults (provider/model/endpoint) dan
// Keychain (API key, lewat KeychainHelper) — pengganti browserSettings
// di DownloadStore yang tidak ada di target native.

struct NativeAIView: View {
    @StateObject private var chatStore = AIChatStore()
    @State private var sidebarSearch = ""
    @State private var collapsedProjects: Set<UUID> = []
    @State private var newProjectName = ""
    @State private var showingNewProject = false
    @State private var renamingSession: AIChatSession?
    @State private var renamingProject: AIChatProject?
    @State private var renameText = ""
    @State private var showingRename = false
    @State private var deletingSession: AIChatSession?
    @State private var showingDeleteSession = false
    @State private var deletingProject: AIChatProject?
    @State private var showingDeleteProject = false
    @State private var provider: AIProvider = .custom
    @State private var model = ""
    @State private var endpoint = ""
    @State private var apiKey = ""
    @State private var keySaved = false
    @State private var messages: [AIChatMessage] = []
    @State private var streamingID: UUID?
    @State private var draft = ""
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var showingSettings = false
    @State private var attachment: AIAttachment?
    @State private var failedIDs: Set<UUID> = []
    @State private var editingMessageID: UUID?
    @State private var stashedDraft = ""
    @State private var showingImageGen = false
    @State private var didLoad = false
    @State private var showingDeleteKey = false
    @State private var requestTask: Task<Void, Never>?
    @State private var usageMessage: AIChatMessage?

    private var missingEndpoint: Bool {
        provider == .custom && endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            chatDetail
        }
        .frame(minWidth: 900, minHeight: 600)
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            chatStore.ensureCurrentSession()
            loadSettings()
            if let current = chatStore.currentSession {
                messages = current.messages
            }
        }
        .onChange(of: chatStore.currentSessionID) { _, _ in
            messages = chatStore.currentSession?.messages ?? []
            failedIDs.removeAll()
            editingMessageID = nil
        }
        .sheet(isPresented: $showingSettings) { settingsSheet }
        .sheet(isPresented: $showingImageGen) { NativeAIImageGenView(provider: provider, apiKey: apiKey) }
        .alert("Ubah nama", isPresented: $showingRename) {
            TextField("Nama baru", text: $renameText)
            Button("Ubah") { confirmRename() }
            Button("Batal", role: .cancel) { renamingSession = nil; renamingProject = nil }
        }
        .alert("Hapus chat ini?", isPresented: $showingDeleteSession) {
            Button("Hapus", role: .destructive) {
                if let s = deletingSession { chatStore.delete(s) }
                deletingSession = nil
            }
            Button("Batal", role: .cancel) { deletingSession = nil }
        }
        .alert("Hapus project ini?", isPresented: $showingDeleteProject) {
            Button("Hapus", role: .destructive) {
                if let p = deletingProject { chatStore.delete(p) }
                deletingProject = nil
            }
            Button("Batal", role: .cancel) { deletingProject = nil }
        }
        .alert("Hapus kunci \(provider.displayName)?", isPresented: $showingDeleteKey) {
            Button("Hapus", role: .destructive) {
                apiKey = ""
                saveSettings()
            }
            Button("Batal", role: .cancel) {}
        } message: {
            Text("API key \(provider.displayName) akan dihapus dari Keychain dan tidak bisa dikembalikan.")
        }
        .alert("Project baru", isPresented: $showingNewProject) {
            TextField("Nama project", text: $newProjectName)
            Button("Buat") {
                let name = newProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { chatStore.createProject(name: name) }
                newProjectName = ""
            }
            Button("Batal", role: .cancel) { newProjectName = "" }
        }
    }

    // MARK: - Sidebar (sesi + project)

    private var sidebar: some View {
        List(selection: Binding(
            get: { chatStore.currentSessionID },
            set: { if let id = $0 { chatStore.currentSessionID = id; } }
        )) {
            Section {
                Button { _ = chatStore.createSession() } label: {
                    Label("Chat baru", systemImage: "plus")
                }
                .buttonStyle(.plain)
                TextField("Cari chat…", text: $sidebarSearch)
                    .textFieldStyle(.roundedBorder)
            }
            ForEach(chatStore.projects) { project in
                Section(isExpanded: Binding(
                    get: { !collapsedProjects.contains(project.id) },
                    set: { expanded in
                        if expanded { collapsedProjects.remove(project.id) }
                        else { collapsedProjects.insert(project.id) }
                    }
                )) {
                    ForEach(projectChats(project).filter(matchesSearch)) { session in
                        chatRow(session)
                    }
                } header: {
                    HStack {
                        Text(project.name)
                        Spacer()
                        Menu {
                            Button("Ubah nama") {
                                renamingProject = project
                                renameText = project.name
                                showingRename = true
                            }
                            Button("Hapus project", role: .destructive) {
                                deletingProject = project
                                showingDeleteProject = true
                            }
                        } label: { Image(systemName: "ellipsis") }
                            .buttonStyle(.plain)
                    }
                }
            }
            Section("Tanpa project") {
                ForEach(chatStore.sessions(in: nil).filter(matchesSearch)) { session in
                    chatRow(session)
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("AI")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showingNewProject = true } label: {
                    Label("Project baru", systemImage: "folder.badge.plus")
                }
            }
        }
    }

    private func chatRow(_ session: AIChatSession) -> some View {
        Label(session.title, systemImage: "message")
            .tag(session.id)
            .contextMenu {
                Button("Ubah nama") {
                    renamingSession = session
                    renameText = session.title
                    showingRename = true
                }
                Menu("Pindah ke project") {
                    Button("Tanpa project") { chatStore.move(session, to: nil) }
                    ForEach(chatStore.projects) { p in
                        Button(p.name) { chatStore.move(session, to: p.id) }
                    }
                }
                Button("Ekspor Markdown") { exportSession(session) }
                Button("Hapus", role: .destructive) {
                    deletingSession = session
                    showingDeleteSession = true
                }
            }
    }

    private func matchesSearch(_ session: AIChatSession) -> Bool {
        let q = sidebarSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        return session.title.localizedCaseInsensitiveContains(q)
            || session.messages.contains { $0.text.localizedCaseInsensitiveContains(q) }
    }

    private func projectChats(_ project: AIChatProject) -> [AIChatSession] {
        chatStore.sessions(in: project)
    }

    private func confirmRename() {
        if let s = renamingSession {
            chatStore.rename(s, to: renameText)
        } else if let p = renamingProject {
            chatStore.rename(p, to: renameText)
        }
        renamingSession = nil
        renamingProject = nil
    }

    // MARK: - Detail chat

    private var chatDetail: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if messages.isEmpty {
                            NativeEmptyState(title: "Tanya apa saja", systemImage: "sparkles",
                                subtitle: "Pilih provider dan isi API key di Pengaturan (ikon gear) sebelum mengirim pesan pertama.")
                                .frame(maxWidth: .infinity)
                        }
                        ForEach(messages) { message in
                            messageBubble(message)
                                .id(message.id)
                        }
                        if isLoading && streamingID == nil {
                            ProgressView().padding(.leading, 4)
                        }
                    }
                    .padding(16)
                }
                .onChange(of: messages) { _, _ in
                    if let last = messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            if let errorText {
                Text(errorText)
                    .font(.caption).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 6)
                    .background(Color.red.opacity(0.08))
            }
            Divider()
            composer
        }
        .navigationTitle(chatStore.currentSession?.title ?? "AI")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { showingImageGen = true } label: {
                    Label("Buat gambar", systemImage: "photo.badge.plus")
                }
                .disabled(provider != .chatgpt || apiKey.isEmpty)
                .help(provider == .chatgpt ? "Buat gambar (ChatGPT)" : "Buat gambar hanya untuk provider ChatGPT")
                Button { showingSettings = true } label: {
                    Label("Pengaturan AI", systemImage: "gearshape")
                }
            }
        }
        .sheet(item: $usageMessage) { message in
            NativeAIUsageView(message: message)
                .frame(minWidth: 420, minHeight: 300)
        }
    }

    private func messageBubble(_ message: AIChatMessage) -> some View {
        let isUser = message.role == "user"
        return HStack {
            if isUser { Spacer(minLength: 60) }
            VStack(alignment: .leading, spacing: 6) {
                if let att = message.attachment {
                    attachmentChip(att)
                }
                if !message.generatedImage.isEmpty, let nsImage = NSImage(data: message.generatedImage) {
                    Image(nsImage: nsImage)
                        .resizable().scaledToFit()
                        .frame(maxWidth: 360, maxHeight: 360)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    if !message.generatedPrompt.isEmpty {
                        Text(message.generatedPrompt).font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                if !message.text.isEmpty {
                    Text(message.text)
                        .textSelection(.enabled)
                }
                ForEach(message.toolLog, id: \.self) { line in
                    Text(line).font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                HStack(spacing: 8) {
                    if let usage = message.usage, usage.hasData {
                        Button(usage.caption) { usageMessage = message }
                            .font(.caption).foregroundStyle(.secondary)
                            .buttonStyle(.plain)
                    }
                    Button { NativePasteboard.copy(message.text) } label: {
                        Label("Salin", systemImage: "doc.on.doc")
                    }
                    .font(.caption).buttonStyle(.plain)
                    if failedIDs.contains(message.id), message.role == "user" {
                        Button("Kirim ulang") { resend(message) }
                            .font(.caption).buttonStyle(.plain)
                    }
                    if editingMessageID == message.id {
                        Button("Batalkan edit") {
                            editingMessageID = nil
                            draft = stashedDraft
                        }
                        .font(.caption).buttonStyle(.plain)
                    } else if isUser {
                        Button("Ubah") {
                            editingMessageID = message.id
                            stashedDraft = draft
                            draft = message.text
                        }
                        .font(.caption).buttonStyle(.plain)
                    }
                }
            }
            .padding(12)
            .background(isUser ? Color.nativeAccent.opacity(0.14) : Color.nativeSurface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.nativeBorder, lineWidth: 1))
            if !isUser { Spacer(minLength: 60) }
        }
    }

    private func attachmentChip(_ att: AIAttachment) -> some View {
        HStack(spacing: 8) {
            if att.isImage, let nsImage = NSImage(data: att.data) {
                Image(nsImage: nsImage)
                    .resizable().scaledToFit()
                    .frame(maxWidth: 120, maxHeight: 120)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Image(systemName: att.isVideo ? "film" : "doc")
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(att.fileName).font(.subheadline).fontWeight(.medium).lineLimit(1)
                Text(att.displaySize).font(.caption).foregroundStyle(.secondary)
                if att.isVideo {
                    Text("Video belum bisa dikirim frame-nya di Native — hanya nama & ukuran yang diteruskan.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let att = attachment {
                HStack {
                    attachmentChip(att)
                    Spacer()
                    Button { attachment = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button { presentAttachmentPicker() } label: {
                    Image(systemName: "paperclip")
                }
                .buttonStyle(.plain)
                .help("Lampirkan file atau foto")
                TextField("Tulis pesan…", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...6)
                if isLoading {
                    Button("Berhenti") { stopRequest() }
                        .buttonStyle(.bordered)
                } else {
                    Button("Kirim") { send() }
                        .buttonStyle(.borderedProminent)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachment == nil)
                }
            }
            Text("\(provider.displayName) • \(model.isEmpty ? "model belum diisi" : model)")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
    }

    // MARK: - Pengiriman + streaming

    private func send() {
        if editingMessageID != nil { confirmEdit(); return }
        let q = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let att = attachment
        guard !isLoading, !q.isEmpty || att != nil else { return }
        guard !apiKey.isEmpty else {
            errorText = "Masukkan API key \(provider.displayName) dulu — kuncinya disimpan di Keychain perangkat ini."
            return
        }
        guard !model.isEmpty else {
            errorText = "Isi nama model dulu."
            return
        }
        guard !missingEndpoint else {
            errorText = "Isi URL endpoint dulu."
            return
        }
        let userText = q.isEmpty ? "Jelaskan lampiran ini." : q
        draft = ""
        attachment = nil
        errorText = nil
        let userMessage = AIChatMessage(role: "user", text: userText, attachment: att)
        messages.append(userMessage)
        startRequest(for: userMessage)
    }

    private func resend(_ message: AIChatMessage) {
        failedIDs.remove(message.id)
        startRequest(for: message)
    }

    private func confirmEdit() {
        guard let id = editingMessageID,
              let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        let q = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        draft = ""
        editingMessageID = nil
        messages[idx].text = q
        messages[idx].attachment = nil
        startRequest(for: messages[idx])
    }

    private func stopRequest() {
        requestTask?.cancel()
        requestTask = nil
        isLoading = false
        streamingID = nil
        persist()
    }

    private func startRequest(for userMessage: AIChatMessage) {
        guard let idx = messages.firstIndex(where: { $0.id == userMessage.id }) else { return }
        failedIDs.remove(userMessage.id)
        let id = UUID()
        streamingID = id
        isLoading = true
        errorText = nil
        let prefix = messages[...idx]
        let history: [(role: String, text: String)] = prefix.dropLast().map { m -> (role: String, text: String) in
            (role: m.role, text: m.text + (m.attachment.map { " [Lampiran: \($0.fileName)]" } ?? ""))
        } + [(role: "user", text: userMessage.text)]
        let onToken: (String) -> Void = { token in
            if let idx = messages.firstIndex(where: { $0.id == id }) {
                messages[idx].text += token
            } else {
                messages.append(AIChatMessage(id: id, role: "assistant", text: token))
            }
        }
        let startedAt = Date()
        let sentModel = model
        var pendingUsage: AIUsage?
        let onUsage: (AIUsage) -> Void = { usage in
            pendingUsage = usage
            if let idx = messages.firstIndex(where: { $0.id == id }) {
                messages[idx].usage = usage
                messages[idx].modelName = sentModel
            }
        }
        let onDone: (String?) -> Void = { message in
            requestTask = nil
            isLoading = false
            streamingID = nil
            let gotAnswer = messages.contains(where: { $0.id == id })
            if var usage = pendingUsage, let idx = messages.firstIndex(where: { $0.id == id }) {
                usage.durationSeconds = Date().timeIntervalSince(startedAt)
                messages[idx].usage = usage
                messages[idx].modelName = sentModel
            }
            if let message {
                errorText = message
            } else if !gotAnswer {
                errorText = "Tidak ada jawaban dari \(provider.displayName). Coba cek model dan kunci API-nya."
            }
            if message != nil || !gotAnswer {
                failedIDs.insert(userMessage.id)
            }
            NativeLog("[AI] \(provider.displayName) / \(sentModel): \(gotAnswer ? "jawaban diterima" : "gagal")\(message.map { " — \($0)" } ?? "")")
            persist()
        }
        requestTask = NativeAIClient.askChat(
            provider: provider, model: model, apiKey: apiKey, endpoint: endpoint,
            attachment: userMessage.attachment, messages: history,
            onToken: onToken, onDone: onDone, onUsage: onUsage
        )
    }

    private func persist() {
        chatStore.updateCurrent(messages: messages)
        chatStore.save()
    }

    // MARK: - Lampiran (NSOpenPanel)

    private func presentAttachmentPicker() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            guard let data = try? Data(contentsOf: url) else {
                errorText = "Tidak bisa membaca \(url.lastPathComponent)."
                return
            }
            guard data.count <= 30 * 1024 * 1024 else {
                errorText = "File terlalu besar (maks 30 MB)."
                return
            }
            attachment = AIAttachment.fromPickedData(fileName: url.lastPathComponent, data: data)
        }
    }

    // MARK: - Pengaturan (UserDefaults + Keychain)

    private var providerKey: String { "mjr-native-ai-provider" }
    private var endpointKey: String { "mjr-native-ai-endpoint" }
    private func modelKey(for provider: AIProvider) -> String { "mjr-native-ai-model-\(provider.rawValue)" }

    private func loadSettings() {
        let stored = UserDefaults.standard.string(forKey: providerKey) ?? AIProvider.custom.rawValue
        provider = AIProvider(rawValue: stored) ?? .custom
        if provider == .meta { provider = .custom }
        model = UserDefaults.standard.string(forKey: modelKey(for: provider)) ?? provider.defaultModel
        // Normalisasi model lama yang sudah pensiun (sama seperti iOS).
        if provider == .balitech, model == "deepseek-v4.1-flash" { model = "bt/deepseek-v4.1-flash" }
        if provider == .gemini, model == "gemini-2.0-flash" { model = "gemini-3.8-flash" }
        if provider == .chatgpt, model == "gpt-4o-mini" { model = "gpt-6-luna" }
        if provider == .claude, model == "claude-3-5-haiku-20241022" { model = "claude-haiku-4-5" }
        endpoint = UserDefaults.standard.string(forKey: endpointKey) ?? ""
        let saved = KeychainHelper.load(account: provider.rawValue) ?? ""
        apiKey = saved
        keySaved = !saved.isEmpty
    }

    private func saveSettings() {
        UserDefaults.standard.set(provider.rawValue, forKey: providerKey)
        UserDefaults.standard.set(model, forKey: modelKey(for: provider))
        UserDefaults.standard.set(endpoint, forKey: endpointKey)
        if apiKey.isEmpty {
            KeychainHelper.delete(account: provider.rawValue)
            keySaved = false
        } else {
            KeychainHelper.save(account: provider.rawValue, value: apiKey)
            keySaved = true
        }
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section("Provider") {
                    Picker("Provider", selection: $provider) {
                        ForEach([AIProvider.gemini, .chatgpt, .claude, .balitech, .custom]) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(provider.keyInfo).font(.caption).foregroundStyle(.secondary)
                    if let urlString = provider.keyURL, let url = URL(string: urlString) {
                        Link("Dapatkan API key \(provider.displayName)…", destination: url)
                    }
                }
                Section("Model") {
                    modelPicker
                    if modelIsCustom {
                        TextField("Nama model", text: $model)
                    }
                }
                if provider == .custom {
                    Section("Endpoint") {
                        TextField("https://host/v3", text: $endpoint)
                            .autocorrectionDisabled()
                        Text("URL dasar endpoint-nya — boleh juga ditempel lengkap sampai /chat/completions. Permintaan dikirim persis seperti contoh curl: POST, header Authorization Bearer, body model + messages.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("API key") {
                    SecureField("API key \(provider.displayName)", text: $apiKey)
                    Text(keySaved ? "Kunci tersimpan di Keychain perangkat ini." : "Kunci disimpan di Keychain perangkat ini, bukan di file pengaturan.")
                        .font(.caption).foregroundStyle(.secondary)
                    if keySaved {
                        Button("Hapus kunci tersimpan", role: .destructive) {
                            showingDeleteKey = true
                        }
                    }
                }
            }
            .navigationTitle("Pengaturan AI")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Selesai") {
                        saveSettings()
                        showingSettings = false
                    }
                }
            }
            .onChange(of: provider) { _, newValue in
                model = UserDefaults.standard.string(forKey: modelKey(for: newValue)) ?? newValue.defaultModel
                endpoint = UserDefaults.standard.string(forKey: endpointKey) ?? ""
                let saved = KeychainHelper.load(account: newValue.rawValue) ?? ""
                apiKey = saved
                keySaved = !saved.isEmpty
            }
        }
        .frame(minWidth: 520, minHeight: 560)
    }

    private var modelIsCustom: Bool {
        switch provider {
        case .balitech: return !AIProvider.isBalitechCatalogModel(model)
        case .gemini: return !AIProvider.isGeminiCatalogModel(model)
        case .chatgpt: return !AIProvider.isChatGPTCatalogModel(model)
        case .claude: return !AIProvider.isClaudeCatalogModel(model)
        case .custom, .meta: return true
        }
    }

    @ViewBuilder
    private var modelPicker: some View {
        switch provider {
        case .balitech:
            Picker("Model", selection: AIProvider.balitechModelPickerBinding(model: $model)) {
                ForEach(AIProvider.balitechModels, id: \.id) { m in Text(m.name).tag(m.id) }
                Text("Kustom…").tag(AIProvider.balitechCustomTag)
            }
        case .gemini:
            Picker("Model", selection: AIProvider.geminiModelPickerBinding(model: $model)) {
                ForEach(AIProvider.geminiModels, id: \.id) { m in Text(m.name).tag(m.id) }
                Text("Kustom…").tag(AIProvider.geminiCustomTag)
            }
        case .chatgpt:
            Picker("Model", selection: AIProvider.chatgptModelPickerBinding(model: $model)) {
                ForEach(AIProvider.chatgptModels, id: \.id) { m in Text(m.name).tag(m.id) }
                Text("Kustom…").tag(AIProvider.chatgptCustomTag)
            }
        case .claude:
            Picker("Model", selection: AIProvider.claudeModelPickerBinding(model: $model)) {
                ForEach(AIProvider.claudeModels, id: \.id) { m in Text(m.name).tag(m.id) }
                Text("Kustom…").tag(AIProvider.claudeCustomTag)
            }
        case .custom, .meta:
            TextField("Nama model", text: $model)
        }
    }

    // MARK: - Ekspor

    private func exportSession(_ session: AIChatSession) {
        var lines = [
            "# \(session.title)",
            "",
            "Diekspor dari MJR Browser Native pada \(session.updatedAt.formatted(date: .long, time: .shortened)).",
            "",
        ]
        for message in session.messages {
            lines.append(message.role == "user" ? "## Pengguna" : "## Asisten")
            if let att = message.attachment {
                lines.append("[Lampiran: \(att.fileName) (\(att.displaySize))]")
            }
            if !message.generatedImage.isEmpty {
                lines.append("[Gambar dibuat AI: \(message.generatedPrompt)]")
            }
            lines.append(message.text)
            for line in message.toolLog {
                lines.append("> Perkakas: \(line)")
            }
            lines.append("")
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(session.title).md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - Detail pemakaian token

private struct NativeAIUsageView: View {
    var message: AIChatMessage
    var usage: AIUsage { message.usage ?? AIUsage() }

    var body: some View {
        NavigationStack {
            List {
                Section("Model") {
                    LabeledContent("Model", value: message.modelName.isEmpty ? "—" : message.modelName)
                    LabeledContent("Total token", value: AIUsage.formatted(usage.totalTokens))
                    LabeledContent("Kecepatan", value: usage.tokensPerSecond > 0 ? String(format: "%.1f token/dtk", usage.tokensPerSecond) : "—")
                }
                Section("Rincian") {
                    row("Input", usage.inputTokens)
                    row("Input tanpa cache", usage.uncachedInputTokens)
                    row("Cache dibaca", usage.cachedInputTokens)
                    row("Cache ditulis", usage.cacheWriteTokens)
                    row("Output", usage.outputTokens)
                    row("Output penalaran", usage.reasoningTokens)
                    LabeledContent("Request API", value: "\(usage.requests)")
                    if usage.durationSeconds > 0 {
                        LabeledContent("Waktu", value: String(format: "%.1f dtk", usage.durationSeconds))
                    }
                }
            }
            .navigationTitle("Pemakaian token")
        }
    }

    private func row(_ label: String, _ value: Int) -> some View {
        LabeledContent(label, value: AIUsage.formatted(value))
    }
}

// MARK: - Buat gambar (ChatGPT Images API)

private struct NativeAIImageGenView: View {
    var provider: AIProvider
    var apiKey: String
    @State private var prompt = ""
    @State private var size = "1024x1024"
    @State private var imageModel = AIProvider.chatgptImageModels[0].id
    @State private var imageData: Data?
    @State private var busy = false
    @State private var errorText: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Prompt") {
                    TextField("Gambar apa yang dibuat…", text: $prompt, axis: .vertical)
                        .lineLimit(1...4)
                    Picker("Ukuran", selection: $size) {
                        ForEach(["1024x1024", "1024x1536", "1536x1024"], id: \.self) { Text($0) }
                    }
                    .pickerStyle(.segmented)
                    Picker("Model", selection: $imageModel) {
                        ForEach(AIProvider.chatgptImageModels, id: \.id) { m in Text(m.name).tag(m.id) }
                    }
                    Button("Buat gambar") { generate() }
                        .disabled(busy || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || apiKey.isEmpty)
                }
                if busy {
                    ProgressView("Membuat gambar…")
                }
                if let errorText {
                    Text(errorText).font(.caption).foregroundStyle(.red)
                }
                if let imageData, let nsImage = NSImage(data: imageData) {
                    Section("Hasil") {
                        Image(nsImage: nsImage)
                            .resizable().scaledToFit()
                            .frame(maxWidth: 480, maxHeight: 480)
                        Button("Simpan ke Downloads") { saveImage(imageData) }
                    }
                }
            }
            .navigationTitle("Buat gambar")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Tutup") { dismiss() }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 520)
    }

    private func generate() {
        busy = true
        errorText = nil
        imageData = nil
        let model = imageModel
        _ = NativeAIClient.generateImage(prompt: prompt, model: model, size: size, apiKey: apiKey) { data, error in
            busy = false
            if let data {
                imageData = data
            } else {
                errorText = error ?? "Gagal membuat gambar."
            }
        }
    }

    private func saveImage(_ data: Data) {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let dest = downloads.appendingPathComponent("mjr-ai-image-\(Int(Date().timeIntervalSince1970)).png")
        try? data.write(to: dest)
        NSWorkspace.shared.activateFileViewerSelecting([dest])
    }
}
