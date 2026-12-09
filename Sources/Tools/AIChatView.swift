import SwiftUI
import UniformTypeIdentifiers
import AVFoundation

// MARK: - AI chat tab
//
// A dedicated chat column next to the Browser tab. It talks to the same
// providers as the Ask AI sheet, but keeps a multi-turn history, and its
// own provider choice defaults to Custom — any OpenAI-compatible
// chat/completions endpoint (the format from the user's own gateway),
// configured with a base URL, a model name and an API key. Chats persist
// in sessions grouped into projects, Kimi-style, via AIChatStore.

struct AIChatView: View {
    @EnvironmentObject var store: DownloadStore
    @StateObject private var chatStore = AIChatStore()
    @State private var showingSidebar = false
    @State private var sidebarSearch = ""
    @State private var collapsedProjects: Set<UUID> = []
    @State private var projectsSectionExpanded = true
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
    @State private var didLoadSession = false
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
    @State private var showingModelPicker = false
    @State private var openSettingsAfterPicker = false
    @State private var attachment: AIAttachment?
    @State private var attachmentPicker = AIAttachmentPicker()
    @State private var failedIDs: Set<UUID> = []
    @State private var editingMessageID: UUID?
    @State private var stashedDraft = ""
    @State private var pendingHandoff: AIChatHandoff?
    @State private var viewerImage: ViewableImage?
    @State private var usageMessage: AIChatMessage?
    @State private var requestTask: Task<Void, Never>?
    /// Persetujuan tool agen (audit v1.2.46 M1): nama + argumen
    /// tool mutasi yang menunggu jawaban pengguna, dan continuation
    /// yang dilanjutkan tombol Izinkan/Tolak di alert.
    @State private var toolApprovalName = ""
    @State private var toolApprovalArgs = ""
    @State private var showingToolApproval = false
    @State private var toolApprovalContinuation: CheckedContinuation<Bool, Never>?
    @StateObject private var transcriber = SpeechTranscriber()
    @State private var dictationBase = ""
    @State private var showingImageGen = false
    @State private var composerActionsExpanded = false
    @State private var libraryProject: AIChatProject?
    @State private var exportingSession: AIChatSession?
    @State private var exportShareText: String?
    @State private var exportNotice: String?
    @State private var shareText: String?
    @StateObject private var speaker = MisterAISpeaker()
    @FocusState private var inputFocused: Bool

    /// Nama model yang ramah dibaca: nama katalog kalau modelnya ada
    /// di katalog provider, kalau tidak id mentahnya apa adanya.
    private var modelDisplayName: String {
        let id = model.isEmpty ? provider.defaultModel : model
        return provider.catalogEntries.first(where: { $0.id == id })?.name ?? id
    }

    var body: some View {
        ZStack(alignment: .leading) {
            NavigationStack {
            VStack(spacing: 0) {
                // Header ala mockup: tombol riwayat (lencana = jumlah
                // chat tersimpan), judul + status model, tombol
                // pengaturan (titik biru kalau kunci belum diisi).
                HStack {
                    Button { showingSidebar = true } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "sidebar.left")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(Color.mjrAccent)
                                .frame(width: 44, height: 44)
                                .background(Color.mjrSurface, in: Circle())
                                .overlay(Circle().strokeBorder(Color.mjrBorder, lineWidth: 1))
                            if chatStore.sessions.count > 0 {
                                Text("\(chatStore.sessions.count)")
                                    .font(.caption2).fontWeight(.bold)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(Color.mjrAccent, in: Capsule())
                                    .offset(x: 4, y: -4)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    VStack(spacing: 2) {
                        Text("AI Asisten").font(.headline)
                        Text("Model: \(modelDisplayName) • \(keySaved ? "Kunci terisi" : "Kunci belum diisi")")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button { showingSettings = true } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "gearshape")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(Color.mjrAccent)
                                .frame(width: 44, height: 44)
                                .background(Color.mjrSurface, in: Circle())
                                .overlay(Circle().strokeBorder(Color.mjrBorder, lineWidth: 1))
                            if !keySaved {
                                Circle().fill(Color.mjrAccent).frame(width: 10, height: 10)
                                    .overlay(Circle().strokeBorder(Color.mjrSurface, lineWidth: 2))
                                    .offset(x: -2, y: 2)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16).padding(.top, 10)
                // Kartu pemilih model: ketuk untuk membuka pemilih
                // model cepat. Pil modenya menunjukkan Mode Agen
                // (perkakas aktif) atau Fast Mode (jawab langsung
                // tanpa perkakas).
                Button { showingModelPicker = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(LinearGradient(colors: [Color.mjrAccent, Color.purple], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 14))
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 5) {
                                Text(modelDisplayName).font(.headline).lineLimit(1)
                                Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                                Circle().fill(keySaved ? Color.mjrSuccess : Color.mjrWarning).frame(width: 8, height: 8)
                            }
                            Text(agentToolsActive ? "Mode Agen" : "Fast Mode")
                                .font(.caption).fontWeight(.semibold)
                                .foregroundStyle(Color.mjrSuccess)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Color.mjrSuccess.opacity(0.12), in: Capsule())
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.mjrSurface, in: RoundedRectangle(cornerRadius: 20))
                    .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Color.mjrBorder, lineWidth: 1))
                    .shadow(color: .black.opacity(0.05), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16).padding(.top, 12)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if messages.isEmpty {
                                emptyState
                            } else {
                                ForEach(messages) { message in
                                    bubble(message)
                                }
                                // Saran lanjutan di bawah jawaban
                                // terakhir — ketuk untuk mengirim.
                                if let last = messages.last, last.role == "assistant", !last.text.isEmpty, !isLoading {
                                    suggestionChipsRow
                                }
                            }
                            if isLoading, messages.first(where: { $0.id == streamingID }) == nil {
                                HStack { ProgressView(); Text("Menjawab…").foregroundStyle(.secondary) }
                                    .font(.subheadline)
                            }
                        }
                        .padding(16)
                    }
                    // Keyboard dismissal: drag the messages down to
                    // dismiss interactively (like any chat app), or tap
                    // a message — otherwise the keyboard covers the tab
                    // bar and the user cannot switch tabs. The tap is a
                    // simultaneous gesture so it never swallows the
                    // text's own double-tap-to-select-word gesture.
                    .scrollDismissesKeyboard(.interactively)
                    .simultaneousGesture(TapGesture().onEnded { inputFocused = false })
                    .onChange(of: messages) { _ in
                        if let last = messages.last {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }
                if let errorText {
                    Text(errorText)
                        .font(.subheadline).foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(Color(.secondarySystemBackground))
                }
                if let att = attachment {
                    HStack(spacing: 8) {
                        if att.isImage, let uiImage = UIImage(data: att.data) {
                            Image(uiImage: uiImage).resizable().scaledToFill()
                                .frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 8))
                        } else if att.isVideo, let first = att.videoFrames.first, let uiImage = UIImage(data: first) {
                            Image(uiImage: uiImage).resizable().scaledToFill()
                                .frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(alignment: .center) {
                                    Image(systemName: "play.fill").font(.caption).foregroundStyle(.white)
                                        .shadow(radius: 2)
                                }
                        } else {
                            Image(systemName: att.isVideo ? "film" : "doc.fill").font(.title3).foregroundStyle(.secondary)
                                .frame(width: 40, height: 40)
                                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(att.fileName).font(.subheadline).lineLimit(1)
                            Text(att.displaySize).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { attachment = nil } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 12).padding(.top, 8)
                }
                if editingMessageID != nil {
                    HStack(spacing: 6) {
                        Image(systemName: "pencil")
                        Text("Mengubah pesan").font(.subheadline)
                        Spacer()
                        Button("Batal") { cancelEdit() }
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.top, 8)
                }
                if transcriber.isRecording {
                    HStack(spacing: 6) {
                        Image(systemName: "mic.fill").foregroundStyle(.red)
                        Text("Mendengarkan… ketuk mikrofon lagi untuk berhenti.")
                            .font(.subheadline)
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.top, 8)
                }
                // iOS 26 Messages-style composer: one glass capsule
                // holding a "+" action menu, the field, and a trailing
                // button that swaps between mic and send like
                // Messages does. Photo/file/image-generation live
                // behind "+" so the row no longer stretches across
                // the screen.
                VStack(alignment: .leading, spacing: 8) {
                    if composerActionsExpanded {
                        HStack(spacing: 20) {
                            composerActionButton(icon: "photo", label: "Foto") {
                                composerActionsExpanded = false
                                pickPhoto()
                            }
                            composerActionButton(icon: "film", label: "Video") {
                                composerActionsExpanded = false
                                pickVideo()
                            }
                            composerActionButton(icon: "folder", label: "File") {
                                composerActionsExpanded = false
                                pickFile()
                            }
                            composerActionButton(icon: "wand.and.stars", label: "Gambar AI") {
                                composerActionsExpanded = false
                                showingImageGen = true
                            }
                        }
                        .padding(.horizontal, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    HStack(spacing: 4) {
                        Button {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                composerActionsExpanded.toggle()
                            }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 32, height: 32)
                                .background(Color(.tertiarySystemFill), in: Circle())
                                .rotationEffect(.degrees(composerActionsExpanded ? 45 : 0))
                        }
                        .disabled(isLoading)
                        TextField("Tulis pesan…", text: $draft, axis: .vertical)
                            .lineLimit(1...4)
                            .focused($inputFocused)
                            .padding(.vertical, 8)
                            .onSubmit { send() }
                        if isLoading {
                            Button { stopRequest() } label: {
                                Image(systemName: "stop.circle.fill")
                                    .font(.system(size: 30))
                                    .foregroundStyle(.red)
                            }
                            .frame(width: 34, height: 34)
                        } else if canSend {
                            Button { send() } label: {
                                Image(systemName: editingMessageID == nil ? "arrow.up" : "checkmark")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .background(Color.mjrAccent, in: Circle())
                            }
                        } else {
                            Button { toggleDictation() } label: {
                                Image(systemName: transcriber.isRecording ? "mic.fill" : "mic")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(transcriber.isRecording ? .red : .primary)
                                    .frame(width: 32, height: 32)
                                    .background(Color(.tertiarySystemFill), in: Circle())
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                    .mjrGlassCapsule()
                    .overlay(Capsule().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
            }
            // Fixed 12pt: the TabView's safeAreaInset already parks the
            // column's bottom edge above the pill, so the field only
            // needs a small gap — the old 72pt (from the discarded
            // bar-height measurement) floated it far above the bar.
            // v1.2.46: clearance Bening dihapus bersama tab bar
            // kustom — TabView sistem meng-inset composer sendiri,
            // padding tetap 12 seperti semula.
            .padding(.bottom, 12)
            .background(Color.mjrBackground)
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showingSettings) {
                AIChatSettingsView(provider: $provider, model: $model, endpoint: $endpoint, apiKey: $apiKey, keySaved: $keySaved)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingModelPicker) {
                ModelPickerSheet(provider: $provider, model: $model, endpoint: $endpoint, apiKey: $apiKey, keySaved: $keySaved) {
                    openSettingsAfterPicker = true
                    showingModelPicker = false
                }
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .onChange(of: showingModelPicker) { showing in
                if !showing, openSettingsAfterPicker {
                    openSettingsAfterPicker = false
                    showingSettings = true
                }
            }
            .sheet(isPresented: $showingImageGen) {
                ImageGenerationView(provider: provider, apiKey: apiKey) { data, prompt in
                    addGeneratedImage(data, prompt: prompt)
                }
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
            }
            .sheet(item: $libraryProject) { project in
                ProjectLibraryView(project: project, chatStore: chatStore)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: Binding(get: { exportShareText != nil }, set: { if !$0 { exportShareText = nil } })) {
                if let exportShareText {
                    ActivityView(activityItems: [exportShareText])
                }
            }
            .sheet(isPresented: Binding(get: { shareText != nil }, set: { if !$0 { shareText = nil } })) {
                if let shareText {
                    ActivityView(activityItems: [shareText])
                }
            }
            .confirmationDialog("Ekspor chat", isPresented: Binding(get: { exportingSession != nil }, set: { if !$0 { exportingSession = nil } })) {
                Button("Simpan ke File Saya (.md)") { exportSession(saveToFiles: true) }
                Button("Bagikan (.md)") { exportSession(saveToFiles: false) }
                Button("Batal", role: .cancel) { exportingSession = nil }
            }
            .alert("Ekspor chat", isPresented: Binding(get: { exportNotice != nil }, set: { if !$0 { exportNotice = nil } })) {
                Button("OK", role: .cancel) { exportNotice = nil }
            } message: {
                Text(exportNotice ?? "")
            }
        }
        .onDisappear {
            inputFocused = false
            requestTask?.cancel()
            transcriber.stop()
            speaker.stop()
        }
        .onChange(of: transcriber.liveText) { text in
            guard transcriber.isRecording else { return }
            draft = dictationBase + (dictationBase.isEmpty || text.isEmpty ? "" : " ") + text
        }
        .onChange(of: transcriber.errorMessage) { message in
            // Dictation failures used to be silent — the mic just
            // looked dead. Surface the reason in the error banner.
            if let message { errorText = message }
        }
        .onChange(of: transcriber.isRecording) { recording in
            if !recording { dictationBase = draft } else { errorText = nil }
        }
        .onAppear {
            provider = AIProvider(rawValue: store.browserSettings.aiChatProvider) ?? .custom
            if provider == .meta { provider = .custom }
            loadModelAndKey()
            if !didLoadSession {
                didLoadSession = true
                chatStore.ensureCurrentSession()
                messages = chatStore.currentSession?.messages ?? []
            }
        }
        .onChange(of: messages) { _ in
            if !isLoading { persist() }
        }
        .onChange(of: store.aiHandoff) { _ in consumeHandoffIfPresent() }
        .onAppear { consumeHandoffIfPresent() }
        .onChange(of: isLoading) { loading in
            if !loading, let handoff = pendingHandoff {
                pendingHandoff = nil
                importHandoff(handoff)
            }
        }
        .alert("Proyek baru", isPresented: $showingNewProject) {
            TextField("Nama proyek", text: $newProjectName)
            Button("Batal", role: .cancel) { newProjectName = "" }
            Button("Buat") {
                let name = newProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { chatStore.createProject(name: name) }
                newProjectName = ""
            }
        }
        .alert("Ubah nama", isPresented: $showingRename) {
            TextField("Nama", text: $renameText)
            Button("Batal", role: .cancel) { renamingSession = nil; renamingProject = nil }
            Button("Simpan") {
                let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    if let session = renamingSession { chatStore.rename(session, to: name) }
                    if let project = renamingProject { chatStore.rename(project, to: name) }
                }
                renamingSession = nil; renamingProject = nil
            }
        }
        .alert("Hapus chat ini?", isPresented: $showingDeleteSession) {
            Button("Hapus", role: .destructive) {
                if let session = deletingSession {
                    let wasCurrent = session.id == chatStore.currentSessionID
                    chatStore.delete(session)
                    if wasCurrent { messages = chatStore.currentSession?.messages ?? [] }
                    failedIDs = []; editingMessageID = nil; errorText = nil
                }
                deletingSession = nil
            }
            Button("Batal", role: .cancel) { deletingSession = nil }
        } message: {
            Text("Chat yang dihapus tidak bisa dikembalikan.")
        }
        .alert("Hapus proyek ini?", isPresented: $showingDeleteProject) {
            Button("Hapus", role: .destructive) {
                if let project = deletingProject { chatStore.delete(project) }
                deletingProject = nil
            }
            Button("Batal", role: .cancel) { deletingProject = nil }
        } message: {
            Text("Chat di dalamnya tidak ikut terhapus, hanya pindah ke Obrolan.")
        }
        .alert("Izinkan AI menjalankan tool ini?", isPresented: $showingToolApproval) {
            Button("Izinkan") {
                toolApprovalContinuation?.resume(returning: true)
                toolApprovalContinuation = nil
            }
            Button("Tolak", role: .cancel) {
                toolApprovalContinuation?.resume(returning: false)
                toolApprovalContinuation = nil
            }
        } message: {
            // Argumen ditampilkan apa adanya supaya pengguna bisa
            // melihat persis apa yang akan dijalankan — termasuk
            // script JS atau URL yang diminta model.
            Text("\(toolApprovalName)\n\(toolApprovalArgs)")
        }
            if showingSidebar {
                Color.black.opacity(0.3)
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .onTapGesture { showingSidebar = false }
                sidebar
                    .transition(.move(edge: .leading))
            }
        }
        .animation(.default, value: showingSidebar)
    }

    /// Saran cepat: ketuk untuk langsung mengirim promptnya.
    private var suggestionPrompts: [(icon: String, text: String)] {
        [
            (icon: "lightbulb", text: "Cara unduh file?"),
            (icon: "folder", text: "Cek file saya"),
            (icon: "film", text: "Unduh dari medsos"),
            (icon: "bolt", text: "Optimasi kecepatan"),
        ]
    }

    private func sendSuggestion(_ text: String) {
        draft = text
        send()
    }

    /// Baris chip saran lanjutan di bawah jawaban terakhir.
    private var suggestionChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(suggestionPrompts.indices, id: \.self) { i in
                    let suggestion = suggestionPrompts[i]
                    Button { sendSuggestion(suggestion.text) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: suggestion.icon).font(.caption)
                            Text(suggestion.text).font(.subheadline)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.mjrSurface, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.mjrBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(isLoading)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            // Identitas asisten: avatar robot + status online.
            ZStack(alignment: .bottomTrailing) {
                MisterAIAvatar(size: 72)
                Circle().fill(keySaved ? Color.mjrSuccess : Color.mjrWarning)
                    .frame(width: 16, height: 16)
                    .overlay(Circle().strokeBorder(Color.mjrBackground, lineWidth: 3))
                    .offset(x: -2, y: -2)
            }
            VStack(spacing: 4) {
                Text("Mister AI").font(.title3).fontWeight(.bold)
                Text(keySaved ? "Kunci terisi • Siap membantu" : "Kunci API belum diisi")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Text("Halo! Ada yang bisa saya bantu hari ini?")
                .font(.subheadline)
                .multilineTextAlignment(.center)
            // Kartu saran cepat untuk chat baru.
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(suggestionPrompts.indices, id: \.self) { i in
                    let suggestion = suggestionPrompts[i]
                    Button { sendSuggestion(suggestion.text) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: suggestion.icon).foregroundStyle(Color.mjrAccent)
                            Text(suggestion.text).font(.subheadline).lineLimit(2)
                            Spacer()
                        }
                        .padding(.horizontal, 12).padding(.vertical, 12)
                        .background(Color.mjrSurface, in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.mjrBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(isLoading)
                }
            }
            VStack(spacing: 6) {
                Text("\(provider.displayName) · \(modelDisplayName)")
                    .font(.subheadline).foregroundStyle(.secondary)
                if provider == .custom {
                    Text(endpoint.isEmpty ? "Endpoint belum diisi." : endpoint)
                        .font(.caption).foregroundStyle(.secondary)
                }
                if apiKey.isEmpty {
                    Button("Isi API key dulu") { showingSettings = true }
                        .font(.subheadline)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                }
                Text("Chat tersimpan di perangkat ini — buka sidebar untuk melihat proyek dan chat lama.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if agentToolsActive {
                    Text("Mode agen aktif: AI bisa memeriksa file, download, dan tab browser lewat perkakas.")
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                // Build stamp, so a screenshot always proves which build is installed.
                Text("Build \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
    }

    // MARK: - Sidebar: projects (Kimi-style) and chats

    private var sidebar: some View {
        VStack(spacing: 0) {
            Button { startNewChat() } label: {
                Label("Chat baru", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 12)
            .padding(.top, 12)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    DisclosureGroup(isExpanded: $projectsSectionExpanded) {
                        VStack(alignment: .leading, spacing: 4) {
                            Button { showingNewProject = true } label: {
                                Label("Proyek baru", systemImage: "folder.badge.plus")
                                    .font(.subheadline)
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, 4)
                            ForEach(filteredProjects) { project in
                                projectGroup(project)
                            }
                        }
                    } label: {
                        Text("Proyek").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.top, 12)
                    Text("Obrolan").font(.subheadline).foregroundStyle(.secondary)
                        .padding(.top, 12)
                    ForEach(ungroupedChats) { session in
                        chatRow(session)
                    }
                    if chatStore.sessions.isEmpty {
                        Text("Belum ada chat.").foregroundStyle(.secondary).font(.subheadline).padding(.top, 16)
                    }
                }
                .padding(.horizontal, 12)
            }
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Cari", text: $sidebarSearch)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color(.secondarySystemBackground), in: Capsule())
                Button { showingSidebar = false } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.bordered)
            }
            .padding(12)
        }
        .frame(width: 300)
        .background(Color(.systemBackground))
    }

    private func projectGroup(_ project: AIChatProject) -> some View {
        DisclosureGroup(isExpanded: projectExpandedBinding(for: project)) {
            ForEach(projectChats(project)) { session in
                chatRow(session)
            }
            Button { libraryProject = project } label: {
                HStack {
                    Image(systemName: "photo.on.rectangle.angled").foregroundStyle(.secondary)
                    Text("Pustaka").font(.subheadline)
                    Spacer()
                    Text("\(chatStore.libraryFiles(in: project).count)").font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .padding(.vertical, 6).padding(.horizontal, 8)
            }
            .buttonStyle(.plain)
        } label: {
            projectLabel(project)
        }
    }

    private func projectLabel(_ project: AIChatProject) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "folder").foregroundStyle(.secondary)
            Text(project.name).font(.subheadline).lineLimit(1)
            Spacer()
            Text("\(chatStore.sessions(in: project).count)").font(.caption).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button { renamingProject = project; renameText = project.name; showingRename = true } label: { Label("Ubah nama", systemImage: "pencil") }
            Button("Hapus proyek", role: .destructive) { deletingProject = project; showingDeleteProject = true }
        }
    }

    private func chatRow(_ session: AIChatSession) -> some View {
        Button { openSession(session) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title).lineLimit(2).font(.subheadline)
                    Text(session.updatedAt.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if session.id == chatStore.currentSessionID {
                    Image(systemName: "checkmark").font(.caption).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            .padding(.vertical, 6).padding(.horizontal, 8)
            .background(session.id == chatStore.currentSessionID ? Color(.secondarySystemBackground) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button { renamingSession = session; renameText = session.title; showingRename = true } label: { Label("Ubah nama", systemImage: "pencil") }
            Button { exportingSession = session } label: { Label("Ekspor chat", systemImage: "square.and.arrow.up") }
            Menu("Pindahkan ke proyek") {
                Button("Tanpa proyek") { chatStore.move(session, to: nil) }
                ForEach(chatStore.projects) { project in
                    Button(project.name) { chatStore.move(session, to: project.id) }
                }
            }
            Button("Hapus", role: .destructive) { deletingSession = session; showingDeleteSession = true }
        }
    }

    private var searchQuery: String {
        sidebarSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func matchesSearch(_ session: AIChatSession) -> Bool {
        searchQuery.isEmpty || session.title.lowercased().contains(searchQuery)
    }

    private var filteredProjects: [AIChatProject] {
        chatStore.projects.filter { project in
            searchQuery.isEmpty
                || project.name.lowercased().contains(searchQuery)
                || chatStore.sessions(in: project).contains(where: matchesSearch)
        }
    }

    private func projectChats(_ project: AIChatProject) -> [AIChatSession] {
        let all = chatStore.sessions(in: project)
        if searchQuery.isEmpty || project.name.lowercased().contains(searchQuery) { return all }
        return all.filter(matchesSearch)
    }

    private var ungroupedChats: [AIChatSession] {
        chatStore.sessions(in: nil).filter(matchesSearch)
    }

    private func projectExpandedBinding(for project: AIChatProject) -> Binding<Bool> {
        Binding(
            get: { !collapsedProjects.contains(project.id) || !searchQuery.isEmpty },
            set: { expanded in
                if expanded { collapsedProjects.remove(project.id) } else { collapsedProjects.insert(project.id) }
            }
        )
    }

    private func persist() {
        chatStore.updateCurrent(messages: messages)
        chatStore.save()
    }

    /// Consumes a pending Ask-AI handoff, if one is waiting. Called
    /// from onChange AND onAppear: onChange alone misses a handoff
    /// that was set before this view mounted (audit shell M1) — the
    /// tab switch mounts the view, but onChange never fires for the
    /// value that was already there, so the handoff sat unconsumed
    /// until the next one arrived.
    /// Total pemakaian sesi ini (audit M5): jumlah semua pesan yang
    /// providernya melaporkan pemakaian, plus hitungan jawaban
    /// tanpa laporan. Nil kalau tidak ada satu pun pesan yang
    /// melaporkannya.
    private var sessionUsageTotals: (total: AIUsage?, unreported: Int) {
        let reported = messages.compactMap(\.usage).filter(\.hasData)
        let total = reported.isEmpty ? nil : reported.reduce(AIUsage(inputTokens: 0, outputTokens: 0, requests: 0), +)
        let unreported = messages.filter { $0.role == "assistant" && !($0.usage?.hasData ?? false) }.count
        return (total, unreported)
    }

    private func consumeHandoffIfPresent() {
        guard let handoff = store.aiHandoff else { return }
        // Never swap the chat under a running stream: the tokens
        // would land in the imported chat as a stray answer.
        if isLoading {
            pendingHandoff = handoff
        } else {
            importHandoff(handoff)
        }
    }

    /// Takes a conversation handed over from the Ask AI sheet and
    /// opens it as the current saved session.
    private func importHandoff(_ handoff: AIChatHandoff) {
        persist()
        let session = chatStore.importHandoff(title: handoff.title, messages: handoff.messages)
        messages = session.messages
        failedIDs = []
        editingMessageID = nil
        errorText = nil
        draft = ""
        attachment = nil
        store.aiHandoff = nil
    }

    private func openSession(_ session: AIChatSession) {
        persist()
        chatStore.currentSessionID = session.id
        chatStore.save()
        messages = session.messages
        failedIDs = []
        editingMessageID = nil
        errorText = nil
        draft = ""
        attachment = nil
        showingSidebar = false
    }

    private func startNewChat() {
        if let current = chatStore.currentSession, current.messages.isEmpty {
            messages = []
            failedIDs = []
            editingMessageID = nil
            errorText = nil
            draft = ""
            attachment = nil
            showingSidebar = false
            inputFocused = true
            return
        }
        persist()
        chatStore.createSession()
        messages = []
        failedIDs = []
        editingMessageID = nil
        errorText = nil
        draft = ""
        attachment = nil
        showingSidebar = false
        inputFocused = true
    }

    private func bubble(_ message: AIChatMessage) -> some View {
        VStack(alignment: message.role == "user" ? .trailing : .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 10) {
                if message.role == "user" { Spacer(minLength: 48) }
                if message.role == "assistant" {
                    MisterAIAvatar(size: 36)
                }
            VStack(alignment: message.role == "user" ? .trailing : .leading, spacing: 6) {
                if message.role == "assistant" {
                    Text("Mister AI").font(.subheadline).fontWeight(.semibold)
                }
                if let att = message.attachment {
                    if att.isImage, let uiImage = UIImage(data: att.data) {
                        Image(uiImage: uiImage).resizable().scaledToFit()
                            .frame(maxWidth: 220, maxHeight: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .onTapGesture {
                                viewerImage = ViewableImage(image: uiImage, fileName: att.fileName)
                            }
                    } else if att.isVideo, let first = att.videoFrames.first, let uiImage = UIImage(data: first) {
                        Image(uiImage: uiImage).resizable().scaledToFit()
                            .frame(maxWidth: 220, maxHeight: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        HStack(spacing: 6) {
                            Image(systemName: att.isVideo ? "film" : "doc.fill")
                            Text(att.fileName).lineLimit(1)
                            Text(att.displaySize).foregroundStyle(.secondary)
                        }
                        .font(.caption)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color(.tertiarySystemBackground), in: Capsule())
                    }
                }
                if message.role == "assistant" {
                    // Agent-mode tool calls, if any, show as a
                    // collapsible log above the answer.
                    VStack(alignment: .leading, spacing: 6) {
                        if !message.generatedImage.isEmpty, let genImage = UIImage(data: message.generatedImage) {
                            Image(uiImage: genImage).resizable().scaledToFit()
                                .frame(maxWidth: 220, maxHeight: 220)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .onTapGesture {
                                    viewerImage = ViewableImage(image: genImage, fileName: "gambar-ai.png")
                                }
                            if !message.generatedPrompt.isEmpty {
                                Text("Dibuat dari: \"\(message.generatedPrompt)\"")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if !message.toolLog.isEmpty {
                            ToolLogCard(log: message.toolLog)
                        }
                        // Assistant answers render Markdown ChatGPT-style:
                        // headings, bold, code blocks with a copy button,
                        // tables, lists. Double-tap selects a word for
                        // copying; the text stays selectable throughout.
                        MarkdownChatView(text: message.text)
                            .textSelection(.enabled)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(Color.mjrSurface, in: RoundedRectangle(cornerRadius: 20))
                    .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Color.mjrBorder, lineWidth: 1))
                    .shadow(color: .black.opacity(0.05), radius: 4, y: 1)
                    .foregroundStyle(.primary)
                } else {
                    Text(message.text)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .background(
                            LinearGradient(colors: [Color.mjrAccent, Color.indigo], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 20)
                        )
                        .foregroundStyle(.white)
                }
                // Token usage the provider reported, when it reported
                // any: a chip under the bubble, tapping opens the
                // breakdown. When the provider reported nothing (and
                // the answer is finished streaming), say so honestly
                // instead of showing nothing (audit M5).
                if message.role == "assistant", let usage = message.usage, usage.hasData {
                    Button { usageMessage = message } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.fill")
                            Text(usage.caption)
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.mjrSurfaceMuted, in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else if message.role == "assistant", !message.text.isEmpty, streamingID != message.id, !(message.usage?.hasData ?? false) {
                    Text("Pemakaian token tidak dilaporkan provider")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
                // Tombol fungsional di bawah jawaban: salin, buat
                // ulang, bagikan, dan dengarkan (text-to-speech).
                if message.role == "assistant", !message.text.isEmpty {
                    HStack(spacing: 20) {
                        Button { UIPasteboard.general.string = message.text } label: {
                            Label("Salin", systemImage: "doc.on.doc")
                        }
                        Button { regenerate(message) } label: {
                            Label("Buat ulang", systemImage: "arrow.clockwise")
                        }
                        .disabled(isLoading)
                        Button { shareText = message.text } label: {
                            Label("Bagikan", systemImage: "square.and.arrow.up")
                        }
                        Button { toggleSpeak(message) } label: {
                            Label(speaker.speakingID == message.id ? "Berhenti" : "Dengarkan", systemImage: speaker.speakingID == message.id ? "speaker.wave.2.fill" : "speaker.wave.2")
                        }
                        .disabled(isLoading && streamingID == message.id)
                        .foregroundStyle(speaker.speakingID == message.id ? Color.mjrAccent : Color.secondary)
                    }
                    .labelStyle(.iconOnly)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                }
            }
                if message.role == "assistant" { Spacer(minLength: 48) }
            }
            if message.role == "user", failedIDs.contains(message.id) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Text("Tidak terkirim.").foregroundStyle(.secondary)
                    Button("Kirim ulang") { retry(message) }
                        .disabled(isLoading)
                }
                .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == "user" ? .trailing : .leading)
        .id(message.id)
        .fullScreenCover(item: $viewerImage) { ChatImageViewer(viewable: $0) }
        .sheet(item: $usageMessage) { msg in
            if let usage = msg.usage {
                MessageUsageView(
                    modelName: msg.modelName, usage: usage,
                    sessionTotal: sessionUsageTotals.total,
                    unreportedAnswers: sessionUsageTotals.unreported
                )
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
        }
        .contextMenu {
            if message.role == "user" {
                Button { beginEdit(message) } label: { Label("Ubah pesan", systemImage: "pencil") }
                    .disabled(isLoading)
                Button { UIPasteboard.general.string = message.text } label: { Label("Salin", systemImage: "doc.on.doc") }
            }
        }
    }

    private var missingEndpoint: Bool {
        provider == .custom && endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSend: Bool {
        let textPresent = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // While editing, only the edited text counts — a staged
        // attachment belongs to the next fresh message, not the edit.
        let contentOK = editingMessageID != nil ? textPresent : (textPresent || attachment != nil)
        return contentOK && !isLoading && !apiKey.isEmpty && !model.isEmpty && !missingEndpoint
    }

    /// One action in the composer's expandable "+" strip: a glass
    /// circle with a caption, like the iOS 26 Messages app strip.
    private func composerActionButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .mjrGlassDisc()
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(isLoading)
    }

    private func loadModelAndKey() {
        model = store.browserSettings.aiModels[provider.rawValue] ?? provider.defaultModel
        // The catalog slug carries the bt/ prefix; an older stored
        // bare name for the same model is normalized to it once.
        if provider == .balitech, model == "deepseek-v4.1-flash" {
            model = "bt/deepseek-v4.1-flash"
        }
        // Google retired gemini-2.0-flash (HTTP 404); its own error
        // message names gemini-3.8-flash as the replacement.
        if provider == .gemini, model == "gemini-2.0-flash" {
            model = "gemini-3.8-flash"
        }
        // OpenAI deprecated gpt-4o-mini (shutdown 14 Jan 2027) and
        // names gpt-6-luna as its replacement.
        if provider == .chatgpt, model == "gpt-4o-mini" {
            model = "gpt-6-luna"
        }
        // Anthropic retired claude-3-5-haiku-20241022; the named
        // replacement is Haiku 4.5 (stored here by its alias).
        if provider == .claude, model == "claude-3-5-haiku-20241022" {
            model = "claude-haiku-4-5"
        }
        endpoint = store.browserSettings.aiCustomEndpoint
        let saved = KeychainHelper.load(account: provider.rawValue) ?? ""
        apiKey = saved
        keySaved = !saved.isEmpty
    }

    private func pickPhoto() {
        attachmentPicker.presentPhoto { data, name in
            guard data.count <= 30 * 1024 * 1024 else {
                errorText = "Foto terlalu besar (maks 30 MB)."
                return
            }
            attachment = AIAttachment.fromPickedData(fileName: name, data: data)
        }
    }

    /// Photo-library video: frames are sampled + audio transcribed
    /// off the main thread; the chip appears when processing finishes.
    private func pickVideo() {
        attachmentPicker.presentVideo { url, name in
            Task {
                let att = await AIAttachment.fromVideoFile(fileName: name, url: url)
                try? FileManager.default.removeItem(at: url)
                await MainActor.run { attachment = att }
            }
        }
    }

    private func pickFile() {
        attachmentPicker.presentFile { url in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                errorText = "File tidak bisa dibaca."
                return
            }
            guard data.count <= 20 * 1024 * 1024 else {
                errorText = "File terlalu besar (maks 20 MB)."
                return
            }
            if AIAttachment.isVideoFile(fileName: url.lastPathComponent) {
                let name = url.lastPathComponent
                let mime = UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? "video/mp4"
                Task {
                    let att = await AIAttachment.fromVideoData(fileName: name, mimeType: mime, data: data)
                    await MainActor.run { attachment = att }
                }
                return
            }
            attachment = AIAttachment.fromPickedData(fileName: url.lastPathComponent, data: data)
        }
    }

    private func toggleDictation() {
        if transcriber.isRecording {
            transcriber.stop()
        } else {
            dictationBase = draft
            transcriber.toggle()
        }
    }

    private func addGeneratedImage(_ data: Data, prompt: String) {
        messages.append(AIChatMessage(role: "assistant", text: "", generatedImage: data, generatedPrompt: prompt))
        persist()
    }

    private func exportSession(saveToFiles: Bool) {
        guard let session = exportingSession else { return }
        exportingSession = nil
        let markdown = chatStore.exportMarkdown(for: session)
        if saveToFiles {
            let safe = session.title.replacingOccurrences(of: "/", with: "-")
            let fileName = "Chat - \(safe).md"
            let url = store.downloadsDir.appendingPathComponent(fileName)
            do {
                try markdown.write(to: url, atomically: true, encoding: .utf8)
                exportNotice = "Tersimpan di File Saya/Downloads sebagai \(fileName)."
            } catch {
                exportNotice = "Gagal menyimpan: \(error.localizedDescription)"
            }
        } else {
            exportShareText = markdown
        }
    }

    /// Agent mode only exists on the OpenAI-shape providers: the
    /// tools field is a chat/completions feature, and Gemini/Claude
    /// use different request shapes.
    private var agentToolsActive: Bool {
        store.browserSettings.aiAgentToolsEnabled && [.chatgpt, .custom, .balitech].contains(provider)
    }

    private func send() {
        transcriber.stop()
        speaker.stop()
        composerActionsExpanded = false
        // Confirming an edit re-sends the edited message instead of
        // appending a new one.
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

    /// Sends (or re-sends) one user message: builds the history up to
    /// it — older attachments ride only as name notes — and streams the
    /// answer. A failed attempt marks the message so its bubble can
    /// offer "Kirim ulang".
    private func startRequest(for userMessage: AIChatMessage) {
        guard let idx = messages.firstIndex(where: { $0.id == userMessage.id }) else { return }
        failedIDs.remove(userMessage.id)
        let id = UUID()
        streamingID = id
        isLoading = true
        errorText = nil
        // Older attached messages keep only a name note in the history;
        // the fresh attachment rides as a media part on the newest message.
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
        // Usage arrives just before onDone (or not at all, when the
        // gateway reports none); the duration is stamped in onDone.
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
            persist()
        }
        if agentToolsActive {
            requestTask = AIClient.askChatWithTools(
                provider: provider, model: model, apiKey: apiKey, endpoint: endpoint,
                attachment: userMessage.attachment, messages: history,
                tools: AgentTool.all, store: store,
                onToken: onToken,
                onToolActivity: { line in
                    if let idx = messages.firstIndex(where: { $0.id == id }) {
                        messages[idx].toolLog.append(line)
                    } else {
                        messages.append(AIChatMessage(id: id, role: "assistant", text: "", toolLog: [line]))
                    }
                },
                onDone: onDone,
                onUsage: onUsage,
                onToolApproval: { name, argumentsJSON in
                    // Persetujuan per panggilan tool mutasi (audit
                    // M1): tampilkan alert di MainActor, tunggu
                    // jawaban pengguna lewat continuation.
                    await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                        Task { @MainActor in
                            toolApprovalName = name
                            toolApprovalArgs = argumentsJSON
                            toolApprovalContinuation = cont
                            showingToolApproval = true
                        }
                    }
                }
            )
        } else {
            requestTask = AIClient.askChat(
                provider: provider, model: model, apiKey: apiKey, endpoint: endpoint, attachment: userMessage.attachment, messages: history,
                onToken: onToken,
                onDone: onDone,
                onUsage: onUsage
            )
        }
    }

    /// Stops the running stream (the red Stop button): cancelling the
    /// task makes the stream end quietly with the partial answer,
    /// the same as the Ask AI sheet's Stop. Clearing the flags here
    /// is idempotent with the onDone the cancelled task still fires.
    private func stopRequest() {
        requestTask?.cancel()
        requestTask = nil
        isLoading = false
        streamingID = nil
        // Persetujuan tool yang sedang menunggu ikut ditolak supaya
        // loop agen tidak menggantung di alert yang sudah ditutup.
        if showingToolApproval {
            showingToolApproval = false
            toolApprovalContinuation?.resume(returning: false)
            toolApprovalContinuation = nil
        }
    }

    /// Re-sends a failed message with its original attachment. Any
    /// replies after it (including a partial answer) are dropped and
    /// regenerated.
    private func retry(_ message: AIChatMessage) {
        guard !isLoading,
              let idx = messages.firstIndex(where: { $0.id == message.id }) else { return }
        let droppedIDs = messages[(idx + 1)...].map(\.id)
        failedIDs.subtract(droppedIDs)
        messages = Array(messages[...idx])
        startRequest(for: messages[idx])
    }

    /// Buat ulang jawaban: jawaban lama (dan apa pun setelahnya)
    /// dibuang, lalu pesan user sebelumnya dikirim ulang — pola
    /// yang sama dengan retry(_:).
    private func regenerate(_ message: AIChatMessage) {
        guard !isLoading,
              let idx = messages.firstIndex(where: { $0.id == message.id }),
              let userIdx = messages[..<idx].lastIndex(where: { $0.role == "user" }) else { return }
        let droppedIDs = messages[userIdx...].map(\.id)
        failedIDs.subtract(droppedIDs)
        if speaker.speakingID == message.id { speaker.stop() }
        messages = Array(messages[...userIdx])
        startRequest(for: messages[userIdx])
    }

    /// Bicara/diam untuk satu jawaban: teks Markdown dibersihkan
    /// dulu supaya yang dibaca kalimatnya, bukan sintaksnya.
    private func toggleSpeak(_ message: AIChatMessage) {
        if speaker.speakingID == message.id {
            speaker.stop()
        } else {
            speaker.speak(id: message.id, text: spokenText(from: message.text))
        }
    }

    private func spokenText(from markdown: String) -> String {
        markdown
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: "> ", with: "")
    }

    private func beginEdit(_ message: AIChatMessage) {
        guard !isLoading else { return }
        stashedDraft = draft
        draft = message.text
        editingMessageID = message.id
        inputFocused = true
    }

    private func cancelEdit() {
        draft = stashedDraft
        stashedDraft = ""
        editingMessageID = nil
    }

    /// Applies the edited text, drops everything after the message
    /// (its old answer included), and re-sends it with the original
    /// attachment.
    private func confirmEdit() {
        guard let editID = editingMessageID,
              let idx = messages.firstIndex(where: { $0.id == editID }),
              !isLoading else { return }
        let q = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let droppedIDs = messages[(idx + 1)...].map(\.id)
        failedIDs.subtract(droppedIDs)
        messages[idx].text = q
        messages = Array(messages[...idx])
        draft = ""
        attachment = nil
        stashedDraft = ""
        editingMessageID = nil
        startRequest(for: messages[idx])
    }
}

/// Pembaca jawaban dengan suara (AVSpeech): satu ujaran dalam satu
/// waktu, id-ID, dihentikan saat pesan baru dikirim atau jawabannya
/// dibuat ulang.
private final class MisterAISpeaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var speakingID: UUID?
    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(id: UUID, text: String) {
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "id-ID")
        speakingID = id
        synthesizer.speak(utterance)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        speakingID = nil
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in self?.speakingID = nil }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in self?.speakingID = nil }
    }
}

/// Avatar "Mister AI": kepala robot putih di atas cakram gradasi
/// biru-ungu — identitas asisten di tab AI.
private struct MisterAIAvatar: View {
    var size: CGFloat = 36

    var body: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(colors: [Color.mjrAccent, Color.purple], startPoint: .topLeading, endPoint: .bottomTrailing))
            VStack(spacing: 0) {
                // Antena: titik, lalu tangkai.
                Circle().fill(.white).frame(width: size * 0.09, height: size * 0.09)
                RoundedRectangle(cornerRadius: size * 0.02)
                    .fill(.white)
                    .frame(width: size * 0.045, height: size * 0.1)
                    .padding(.bottom, size * 0.02)
                // Kepala + mata.
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.14)
                        .fill(.white)
                        .frame(width: size * 0.58, height: size * 0.42)
                    HStack(spacing: size * 0.14) {
                        Circle().fill(Color.indigo).frame(width: size * 0.085, height: size * 0.085)
                        Circle().fill(Color.indigo).frame(width: size * 0.085, height: size * 0.085)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
    }
}

// MARK: - AI chat settings (OpenAI-compatible format)

/// Provider, endpoint, model and key for the chat tab. Custom is any
/// OpenAI-compatible chat/completions endpoint: same request shape as
/// ChatGPT — POST, Bearer key, {"model","stream","messages"} — against
/// a user-supplied base URL. Keys go to the Keychain only.
private struct AIChatSettingsView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    @Binding var provider: AIProvider
    @Binding var model: String
    @Binding var endpoint: String
    @Binding var apiKey: String
    @Binding var keySaved: Bool
    @State private var fetchingModels = false
    @State private var fetchStatus: String?
    @State private var newCustomModel = ""
    @State private var pendingDeleteModel: String?

    /// API providers only: Meta has no public API, so it cannot chat
    /// from inside the app and is not offered here.
    private var providers: [AIProvider] { [.gemini, .chatgpt, .claude, .balitech, .custom] }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Provider", selection: $provider) {
                        ForEach(providers) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(provider.keyInfo).font(.caption).foregroundStyle(.secondary)
                }
                Section("Endpoint & model") {
                    if provider == .custom {
                        TextField("https://contoh.com/v3", text: $endpoint)
                            .autocapitalization(.none).autocorrectionDisabled()
                        Text("URL dasar endpoint-nya — boleh juga ditempel lengkap sampai /chat/completions. Permintaan dikirim persis seperti contoh curl kemarin: POST, header Authorization Bearer, body model + messages.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    // One picker for every provider: built-in catalog,
                    // models read from the server, and the user's own
                    // custom ids, then the free-text "Kustom…" row.
                    let known = AIProvider.knownModelIDs(for: provider, settings: store.browserSettings)
                    let discovered = (store.browserSettings.aiDiscoveredModels[provider.rawValue] ?? []).filter { !provider.catalogIDs.contains($0) }
                    let customs = store.browserSettings.aiCustomModels[provider.rawValue] ?? []
                    Picker("Model", selection: AIProvider.modelPickerBinding(model: $model, known: known)) {
                        if !provider.catalogEntries.isEmpty {
                            Section("Bawaan") {
                                ForEach(provider.catalogEntries, id: \.id) { entry in
                                    Text(entry.name).tag(entry.id)
                                }
                            }
                        }
                        if !discovered.isEmpty {
                            Section("Dari server") {
                                ForEach(discovered, id: \.self) { id in
                                    Text(id).tag(id)
                                }
                            }
                        }
                        if !customs.isEmpty {
                            Section("Kustom") {
                                ForEach(customs, id: \.self) { id in
                                    Text(id).tag(id)
                                }
                            }
                        }
                        Text("Kustom…").tag(AIProvider.modelCustomTag)
                    }
                    if !known.contains(model) {
                        TextField("Model", text: $model)
                            .autocapitalization(.none).autocorrectionDisabled()
                    }
                    Text(model).font(.caption).foregroundStyle(.secondary)
                    // Read the list straight from the provider's base URL.
                    HStack(spacing: 10) {
                        Button("Muat model dari server") { fetchModelsFromServer() }
                            .disabled(fetchingModels)
                        if fetchingModels { ProgressView() }
                        Spacer()
                        if let fetchedAt = store.browserSettings.aiModelsFetchedAt[provider.rawValue] {
                            Text("Diperbarui \(RelativeTime.ago(Date(timeIntervalSince1970: fetchedAt)))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .font(.subheadline)
                    if let fetchStatus {
                        Text(fetchStatus).font(.caption).foregroundStyle(.secondary)
                    }
                    // Custom models: as many as wanted, kept per provider.
                    HStack(spacing: 8) {
                        TextField("ID model kustom, mis. bt/model-baru", text: $newCustomModel)
                            .autocapitalization(.none).autocorrectionDisabled()
                        Button("Tambah") { addCustomModel() }
                            .disabled(newCustomModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .font(.subheadline)
                    ForEach(customs, id: \.self) { id in
                        HStack {
                            Text(id).font(.subheadline)
                            Spacer()
                            Button(role: .destructive) { pendingDeleteModel = id } label: {
                                Image(systemName: "trash").font(.subheadline)
                            }
                            .buttonStyle(.plain)
                            .confirmationDialog("Hapus model kustom?", isPresented: Binding(get: { pendingDeleteModel != nil }, set: { if !$0 { pendingDeleteModel = nil } }), presenting: pendingDeleteModel) { modelID in
                                Button("Hapus", role: .destructive) { removeCustomModel(modelID) }
                                Button("Batal", role: .cancel) {}
                            } message: { modelID in
                                Text("Model \"\(modelID)\" akan dihapus dari daftar kustom provider ini.")
                            }
                        }
                    }
                }
                Section("API key") {
                    SecureField("API key \(provider.displayName)", text: $apiKey)
                        .autocapitalization(.none).autocorrectionDisabled()
                    HStack(spacing: 10) {
                        Button("Simpan kunci") {
                            KeychainHelper.save(account: provider.rawValue, value: apiKey)
                            keySaved = true
                        }
                        .disabled(apiKey.isEmpty)
                        if keySaved {
                            Button("Hapus kunci", role: .destructive) {
                                KeychainHelper.delete(account: provider.rawValue)
                                apiKey = ""
                                keySaved = false
                            }
                        }
                        Spacer()
                        if keySaved {
                            Label("Tersimpan di Keychain", systemImage: "lock.fill")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .font(.subheadline)
                    if let keyURL = provider.keyURL, let url = URL(string: keyURL) {
                        Link("Dapatkan API key \(provider.displayName)…", destination: url)
                            .font(.subheadline)
                    }
                }
                if [.chatgpt, .custom, .balitech].contains(provider) {
                    Section("Perkakas AI") {
                        Toggle("Mode agen", isOn: Binding(
                            get: { store.browserSettings.aiAgentToolsEnabled },
                            set: {
                                store.browserSettings.aiAgentToolsEnabled = $0
                                store.saveBrowserSettings()
                            }
                        ))
                        Text("AI boleh memakai perkakas aplikasi: memeriksa file, download, tab browser, dan mengambil isi URL. Hanya untuk provider berformat OpenAI.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Pengaturan AI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Selesai") { dismiss() } } }
            .onChange(of: provider) { newValue in
                store.browserSettings.aiChatProvider = newValue.rawValue
                store.saveBrowserSettings()
                model = store.browserSettings.aiModels[newValue.rawValue] ?? newValue.defaultModel
                if newValue == .balitech, model == "deepseek-v4.1-flash" {
                    model = "bt/deepseek-v4.1-flash"
                }
                if newValue == .gemini, model == "gemini-2.0-flash" {
                    model = "gemini-3.8-flash"
                }
                if newValue == .chatgpt, model == "gpt-4o-mini" {
                    model = "gpt-6-luna"
                }
                if newValue == .claude, model == "claude-3-5-haiku-20241022" {
                    model = "claude-haiku-4-5"
                }
                endpoint = store.browserSettings.aiCustomEndpoint
                let saved = KeychainHelper.load(account: newValue.rawValue) ?? ""
                apiKey = saved
                keySaved = !saved.isEmpty
            }
            .onChange(of: model) { newValue in
                store.browserSettings.aiModels[provider.rawValue] = newValue
                store.saveBrowserSettings()
            }
            .onChange(of: endpoint) { newValue in
                store.browserSettings.aiCustomEndpoint = newValue
                store.saveBrowserSettings()
            }
        }
    }

    /// GET {base}/models (or the provider's own list endpoint) with the
    /// saved key, and cache the ids for the picker. A gateway that
    /// answers with an error keeps the catalog + custom lists; the
    /// error is shown plainly instead of failing silently.
    private func fetchModelsFromServer() {
        fetchingModels = true
        fetchStatus = nil
        let key = apiKey.isEmpty ? (KeychainHelper.load(account: provider.rawValue) ?? "") : apiKey
        ModelDiscovery.fetch(provider: provider, endpoint: endpoint, apiKey: key) { result in
            DispatchQueue.main.async {
                fetchingModels = false
                switch result {
                case .success(let ids):
                    store.browserSettings.aiDiscoveredModels[provider.rawValue] = ids
                    store.browserSettings.aiModelsFetchedAt[provider.rawValue] = Date().timeIntervalSince1970
                    store.saveBrowserSettings()
                    fetchStatus = ids.isEmpty
                        ? "Server tidak mengembalikan model apa pun."
                        : "\(ids.count) model dimuat dari server."
                case .failure(let error):
                    fetchStatus = error.message
                }
            }
        }
    }

    private func addCustomModel() {
        let id = newCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        var list = store.browserSettings.aiCustomModels[provider.rawValue] ?? []
        if !list.contains(id) {
            list.append(id)
            store.browserSettings.aiCustomModels[provider.rawValue] = list
            store.saveBrowserSettings()
        }
        model = id
        newCustomModel = ""
    }

    private func removeCustomModel(_ id: String) {
        var list = store.browserSettings.aiCustomModels[provider.rawValue] ?? []
        list.removeAll { $0 == id }
        store.browserSettings.aiCustomModels[provider.rawValue] = list
        store.saveBrowserSettings()
    }
}

// MARK: - Message usage (token statistics)

/// Quick model picker, opened by tapping the provider pill above the
/// chat: provider + the model list in one bottom sheet, no trip to
/// full Settings. Tapping a model selects it and closes the sheet.
/// The provider/model persistence mirrors AIChatSettingsView's
/// onChange handlers — the two must stay in sync: switching provider
/// loads that provider's saved model, and picking a model saves it
/// per provider. Providers without a list endpoint keep their
/// built-in catalog + custom ids, so the list shows whatever exists.
private struct ModelPickerSheet: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    @Binding var provider: AIProvider
    @Binding var model: String
    @Binding var endpoint: String
    @Binding var apiKey: String
    @Binding var keySaved: Bool
    var onOpenSettings: () -> Void
    @State private var fetchingModels = false
    @State private var fetchStatus: String?
    @State private var newCustomModel = ""
    @State private var pendingDeleteModel: String?

    /// API providers only: Meta has no public API, so it cannot chat
    /// from inside the app and is not offered here.
    private var providers: [AIProvider] { [.gemini, .chatgpt, .claude, .balitech, .custom] }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Provider", selection: $provider) {
                        ForEach(providers) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(provider.keyInfo).font(.caption).foregroundStyle(.secondary)
                }
                let known = AIProvider.knownModelIDs(for: provider, settings: store.browserSettings)
                let discovered = (store.browserSettings.aiDiscoveredModels[provider.rawValue] ?? []).filter { !provider.catalogIDs.contains($0) }
                let customs = store.browserSettings.aiCustomModels[provider.rawValue] ?? []
                if !provider.catalogEntries.isEmpty {
                    Section("Model") {
                        ForEach(provider.catalogEntries, id: \.id) { entry in
                            modelRow(id: entry.id, name: entry.name)
                        }
                    }
                }
                if !discovered.isEmpty {
                    Section("Dari server") {
                        ForEach(discovered, id: \.self) { id in
                            modelRow(id: id, name: id)
                        }
                    }
                }
                if !customs.isEmpty {
                    Section("Kustom") {
                        ForEach(customs, id: \.self) { id in
                            HStack {
                                modelRow(id: id, name: id)
                                Button(role: .destructive) { pendingDeleteModel = id } label: {
                                    Image(systemName: "trash").font(.subheadline)
                                }
                                .buttonStyle(.plain)
                                .confirmationDialog("Hapus model kustom?", isPresented: Binding(get: { pendingDeleteModel != nil }, set: { if !$0 { pendingDeleteModel = nil } }), presenting: pendingDeleteModel) { modelID in
                                    Button("Hapus", role: .destructive) { removeCustomModel(modelID) }
                                    Button("Batal", role: .cancel) {}
                                } message: { modelID in
                                    Text("Model \"\(modelID)\" akan dihapus dari daftar kustom provider ini.")
                                }
                            }
                        }
                    }
                }
                Section {
                    if !known.contains(model) {
                        TextField("ID model", text: $model)
                            .autocapitalization(.none).autocorrectionDisabled()
                    }
                    if provider.catalogEntries.isEmpty && discovered.isEmpty && customs.isEmpty {
                        Text("Belum ada daftar model untuk provider ini. Muat dari server, tambahkan ID kustom, atau ketik langsung di atas.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        Button("Muat model dari server") { fetchModelsFromServer() }
                            .disabled(fetchingModels)
                        if fetchingModels { ProgressView() }
                        Spacer()
                        if let fetchedAt = store.browserSettings.aiModelsFetchedAt[provider.rawValue] {
                            Text("Diperbarui \(RelativeTime.ago(Date(timeIntervalSince1970: fetchedAt)))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .font(.subheadline)
                    if let fetchStatus {
                        Text(fetchStatus).font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        TextField("ID model kustom, mis. bt/model-baru", text: $newCustomModel)
                            .autocapitalization(.none).autocorrectionDisabled()
                        Button("Tambah") { addCustomModel() }
                            .disabled(newCustomModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .font(.subheadline)
                }
                Section {
                    Button { onOpenSettings() } label: {
                        Label("Pengaturan AI lengkap", systemImage: "gearshape")
                    }
                }
            }
            .navigationTitle("Ganti model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Selesai") { dismiss() } } }
            .onChange(of: provider) { newValue in
                store.browserSettings.aiChatProvider = newValue.rawValue
                store.saveBrowserSettings()
                model = store.browserSettings.aiModels[newValue.rawValue] ?? newValue.defaultModel
                if newValue == .balitech, model == "deepseek-v4.1-flash" {
                    model = "bt/deepseek-v4.1-flash"
                }
                if newValue == .gemini, model == "gemini-2.0-flash" {
                    model = "gemini-3.8-flash"
                }
                if newValue == .chatgpt, model == "gpt-4o-mini" {
                    model = "gpt-6-luna"
                }
                if newValue == .claude, model == "claude-3-5-haiku-20241022" {
                    model = "claude-haiku-4-5"
                }
                endpoint = store.browserSettings.aiCustomEndpoint
                let saved = KeychainHelper.load(account: newValue.rawValue) ?? ""
                apiKey = saved
                keySaved = !saved.isEmpty
            }
            .onChange(of: model) { newValue in
                store.browserSettings.aiModels[provider.rawValue] = newValue
                store.saveBrowserSettings()
            }
        }
    }

    private func modelRow(id: String, name: String) -> some View {
        Button {
            model = id
            dismiss()
        } label: {
            HStack {
                Text(name).foregroundStyle(.primary)
                Spacer()
                if model == id {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    /// Same fetch as AIChatSettingsView: GET {base}/models with the
    /// saved key, cache the ids; a gateway error keeps the catalog +
    /// custom lists and shows the error plainly.
    private func fetchModelsFromServer() {
        fetchingModels = true
        fetchStatus = nil
        let key = apiKey.isEmpty ? (KeychainHelper.load(account: provider.rawValue) ?? "") : apiKey
        ModelDiscovery.fetch(provider: provider, endpoint: endpoint, apiKey: key) { result in
            DispatchQueue.main.async {
                fetchingModels = false
                switch result {
                case .success(let ids):
                    store.browserSettings.aiDiscoveredModels[provider.rawValue] = ids
                    store.browserSettings.aiModelsFetchedAt[provider.rawValue] = Date().timeIntervalSince1970
                    store.saveBrowserSettings()
                    fetchStatus = ids.isEmpty
                        ? "Server tidak mengembalikan model apa pun."
                        : "\(ids.count) model dimuat dari server."
                case .failure(let error):
                    fetchStatus = error.message
                }
            }
        }
    }

    private func addCustomModel() {
        let id = newCustomModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        var list = store.browserSettings.aiCustomModels[provider.rawValue] ?? []
        if !list.contains(id) {
            list.append(id)
            store.browserSettings.aiCustomModels[provider.rawValue] = list
            store.saveBrowserSettings()
        }
        model = id
        newCustomModel = ""
    }

    private func removeCustomModel(_ id: String) {
        var list = store.browserSettings.aiCustomModels[provider.rawValue] ?? []
        list.removeAll { $0 == id }
        store.browserSettings.aiCustomModels[provider.rawValue] = list
        store.saveBrowserSettings()
    }
}

// MARK: - Message usage (token statistics)

/// The reference sheet's "Message usage": what the provider reported
/// for one answer — totals, input/output split with cache and
/// reasoning detail, timing and speed. Cost is honestly unavailable:
/// no provider in this app returns cost data.
struct MessageUsageView: View {
    var modelName: String
    var usage: AIUsage
    /// Jumlah pemakaian seluruh pesan sesi ini yang melaporkannya
    /// (audit M5), plus berapa jawaban yang tidak melaporkannya.
    var sessionTotal: AIUsage?
    var unreportedAnswers: Int = 0
    @Environment(\.dismiss) private var dismiss

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.subheadline.weight(.medium))
        }
        .font(.subheadline)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(modelName.isEmpty ? "Model tidak tercatat" : modelName)
                        .font(.headline)
                        .lineLimit(2)
                    Text("Total token")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text(AIUsage.formatted(usage.totalTokens))
                        .font(.system(size: 40, weight: .bold))
                    row("Permintaan", "\(usage.requests)")
                }
                Section {
                    HStack(spacing: 24) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("● Input").font(.subheadline)
                            Text(AIUsage.formatted(usage.inputTokens))
                                .font(.title3.weight(.semibold))
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("● Output").font(.subheadline)
                            Text(AIUsage.formatted(usage.outputTokens))
                                .font(.title3.weight(.semibold))
                        }
                        Spacer()
                    }
                    row("Input tanpa cache", AIUsage.formatted(usage.uncachedInputTokens))
                    row("Cache dibaca", AIUsage.formatted(usage.cachedInputTokens))
                    row("Cache ditulis", AIUsage.formatted(usage.cacheWriteTokens))
                    row("Output penalaran", AIUsage.formatted(usage.reasoningTokens))
                }
                Section("Waktu dan kecepatan") {
                    row("Total waktu", String(format: "%.1f dtk", usage.durationSeconds).replacingOccurrences(of: ".", with: ","))
                    let speed = String(format: "%.1f", usage.tokensPerSecond).replacingOccurrences(of: ".", with: ",")
                    row("Kecepatan keseluruhan", "\(speed) token/dtk")
                }
                Section("Biaya") {
                    Text("Tidak tersedia")
                    Text("Provider yang dipakai aplikasi ini tidak mengembalikan data biaya.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let sessionTotal {
                    Section("Sesi ini") {
                        row("Total token sesi", AIUsage.formatted(sessionTotal.totalTokens))
                        row("Permintaan sesi", "\(sessionTotal.requests)")
                        row("Jawaban tanpa laporan", "\(unreportedAnswers)")
                        Text("Total sesi hanya menjumlah pesan yang providernya melaporkan pemakaian; pesan tanpa laporan tidak ditebak angkanya.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Penggunaan pesan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

// MARK: - Project library (Pustaka)

/// The files attached anywhere inside one project's chats, as a
/// Kimi-style library: tap an image to view it full-screen, tap any
/// other file to share it.
struct ProjectLibraryView: View {
    let project: AIChatProject
    @ObservedObject var chatStore: AIChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var viewerImage: ViewableImage?
    @State private var shareURL: URL?

    var body: some View {
        NavigationStack {
            let files = chatStore.libraryFiles(in: project)
            Group {
                if files.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.largeTitle).foregroundStyle(.secondary)
                        Text("Belum ada file di proyek ini.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text("Foto dan file yang dilampirkan di chat proyek ini akan muncul di sini.")
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding()
                } else {
                    List(files) { file in
                        Button { open(file) } label: {
                            HStack(spacing: 10) {
                                if file.attachment.isImage, let uiImage = UIImage(data: file.attachment.data) {
                                    Image(uiImage: uiImage)
                                        .resizable().scaledToFill()
                                        .frame(width: 44, height: 44).clipped().cornerRadius(8)
                                } else {
                                    Image(systemName: file.attachment.isPDF ? "doc.fill" : "doc")
                                        .font(.title2).foregroundStyle(.secondary)
                                        .frame(width: 44, height: 44)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(file.attachment.fileName).font(.subheadline).lineLimit(1)
                                    Text("\(file.attachment.displaySize) · \(file.sessionTitle)")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Pustaka \(project.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Tutup") { dismiss() }
                }
            }
            .fullScreenCover(item: $viewerImage) { ChatImageViewer(viewable: $0) }
            .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
                if let shareURL {
                    ActivityView(activityItems: [shareURL])
                }
            }
        }
    }

    private func open(_ file: LibraryFile) {
        if file.attachment.isImage, let uiImage = UIImage(data: file.attachment.data) {
            viewerImage = ViewableImage(image: uiImage, fileName: file.attachment.fileName)
        } else {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(file.attachment.fileName)
            if (try? file.attachment.data.write(to: url)) != nil {
                shareURL = url
            }
        }
    }
}

// MARK: - Image generation (ChatGPT provider only)

struct ImageGenerationView: View {
    let provider: AIProvider
    let apiKey: String
    var onImage: (Data, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var prompt = ""
    @State private var model = AIProvider.chatgptImageModels.first?.id ?? ""
    @State private var size = "1024x1024"
    @State private var isGenerating = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Prompt") {
                    TextField("Gambar apa yang mau dibuat…", text: $prompt, axis: .vertical)
                        .lineLimit(3...6)
                }
                Section("Model") {
                    Picker("Model", selection: $model) {
                        ForEach(AIProvider.chatgptImageModels, id: \.id) { model in
                            Text(model.name).tag(model.id)
                        }
                    }
                }
                Section("Ukuran") {
                    Picker("Ukuran", selection: $size) {
                        Text("1024 × 1024").tag("1024x1024")
                        Text("1536 × 1024").tag("1536x1024")
                        Text("1024 × 1536").tag("1024x1536")
                    }
                    .pickerStyle(.segmented)
                }
                if provider != .chatgpt {
                    Section {
                        Text("Buat gambar hanya didukung provider ChatGPT dengan kunci OpenAI langsung. Provider \(provider.displayName) tidak bisa membuat gambar dari app ini.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if let errorText {
                    Section {
                        Text(errorText).font(.subheadline).foregroundStyle(.red)
                    }
                }
                Section {
                    Button(isGenerating ? "Membuat…" : "Buat gambar") { generate() }
                        .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isGenerating || provider != .chatgpt || apiKey.isEmpty)
                }
                if provider == .chatgpt, apiKey.isEmpty {
                    Section {
                        Text("Isi API key ChatGPT dulu di Pengaturan AI (ikon gir di pojok kanan atas tab AI).")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Buat gambar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Batal") { dismiss() }
                }
            }
        }
    }

    private func generate() {
        let value = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        isGenerating = true
        errorText = nil
        _ = AIClient.generateImage(prompt: value, model: model, size: size, apiKey: apiKey) { data, error in
            isGenerating = false
            if let data {
                onImage(data, value)
                dismiss()
            } else {
                errorText = error ?? "Gagal membuat gambar."
            }
        }
    }
}

// MARK: - Agent tool log card

/// The collapsible "Perkakas" log above an assistant answer, as a
/// card of per-call rows instead of a gray wall of text: one row per
/// call with a tinted icon per tool family, the tool name in mono,
/// the result in up to 3 lines, error rows in red, and consecutive
/// identical calls folded into one row with a ×N badge.
struct ToolLogCard: View {
    let log: [String]

    private struct Row: Identifiable {
        let id = UUID()
        let name: String
        let result: String
        let count: Int
        let isError: Bool
    }

    private var rows: [Row] {
        var out: [Row] = []
        for line in log {
            let (name, result) = Self.split(line)
            let isError = Self.looksLikeError(result)
            if let last = out.last, last.name == name, last.result == result, last.isError == isError {
                out[out.count - 1] = Row(name: name, result: result, count: last.count + 1, isError: isError)
            } else {
                out.append(Row(name: name, result: result, count: 1, isError: isError))
            }
        }
        return out
    }

    /// toolActivityLine emits "name: first line of the result".
    private static func split(_ line: String) -> (name: String, result: String) {
        guard let range = line.range(of: ": ") else { return ("perkakas", line) }
        return (String(line[..<range.lowerBound]), String(line[range.upperBound...]))
    }

    private static func looksLikeError(_ result: String) -> Bool {
        let lower = result.lowercased()
        return lower.contains("error") || lower.contains("http 4") || lower.contains("http 5")
            || lower.contains("gagal") || lower.contains("tidak ditemukan")
            || lower.contains("tidak valid") || lower.contains("tidak bisa")
    }

    /// Icon + tint per tool family, so a scan of the log reads as
    /// file / download / browser / devtools / network at a glance.
    private static func style(for name: String) -> (icon: String, tint: Color) {
        switch name {
        case "list_files", "read_file", "write_file":
            return ("folder", .blue)
        case "list_downloads", "manage_download", "add_download", "search_downloads":
            return ("arrow.down.circle", .green)
        case "list_tabs", "open_url", "close_tab", "switch_tab":
            return ("globe", .teal)
        case "run_javascript", "get_page_html":
            return ("chevron.left.forwardslash.chevron.right", .purple)
        case "get_console_logs":
            return ("apple.terminal", .purple)
        case "fetch_url", "get_network_requests":
            return ("arrow.left.arrow.right", .orange)
        case "get_cookies":
            return ("key", .pink)
        case "get_storage":
            return ("cylinder", .cyan)
        case "get_page_info":
            return ("doc.text", .mint)
        case "list_api_requests":
            return ("list.bullet", .teal)
        case "read_api_request":
            return ("doc.text.magnifyingglass", .teal)
        case "send_api_request":
            return ("paperplane", .teal)
        case "list_bookmarks":
            return ("bookmark", .yellow)
        case "list_history":
            return ("clock", .indigo)
        default:
            return ("info.circle", .gray)
        }
    }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(rows) { row in
                    let style = Self.style(for: row.name)
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: style.icon)
                            .font(.caption)
                            .foregroundStyle(row.isError ? .red : style.tint)
                            .frame(width: 26, height: 26)
                            .background((row.isError ? Color.red : style.tint).opacity(0.12), in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(row.name)
                                    .font(.system(.caption, design: .monospaced))
                                    .bold()
                                    .foregroundStyle(row.isError ? .red : .primary)
                                if row.count > 1 {
                                    Text("×\(row.count)")
                                        .font(.caption2).bold()
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Color(.quaternarySystemFill), in: Capsule())
                                }
                            }
                            Text(row.result)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .padding(.top, 8)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "wrench.and.screwdriver")
                    .foregroundStyle(Color.accentColor)
                Text("Perkakas")
                    .font(.subheadline).bold()
                Text("\(log.count)")
                    .font(.caption2).bold()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color.accentColor, in: Capsule())
                Spacer()
            }
        }
        .padding(10)
        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}
