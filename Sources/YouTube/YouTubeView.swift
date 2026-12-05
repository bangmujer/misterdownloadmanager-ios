import SwiftUI
import AVFoundation

/// YouTube downloader in Tools (v1.0.100): paste a link, pick a
/// quality, download. Reuses the proven extraction (VISIONOS client,
/// H.264 rows only) and the direct download+mux path from the media
/// grabber — no page needs to be open. Honest limit: the signed URLs
/// expire within minutes and some videos 403 without a fresh PO token,
/// so a failed row may need a retry; made-for-kids videos fall back
/// to the stock client and may still refuse.
struct YouTubeView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    @State private var link = ""
    @State private var formats: [GrabbedMedia] = []
    @State private var videoTitle: String?
    @State private var loading = false
    @State private var note = ""
    @State private var busy: Set<String> = []
    @State private var downloaded: Set<String> = []
    @State private var mode: YTMode = .video
    @State private var progress: [String: Double] = [:]

    enum YTMode: String, CaseIterable {
        case video = "Video"
        case audio = "Musik"
    }

    private func key(_ media: GrabbedMedia, _ kind: String) -> String { kind + media.id.uuidString }

    /// One download button per row: the tab decides the mode, so the
    /// Video/Audio button pair is gone (v1.1.1).
    private func downloadKey(for media: GrabbedMedia) -> String {
        key(media, mode == .video ? "v" : "a")
    }

    private var shownFormats: [GrabbedMedia] {
        mode == .video ? formats.filter { $0.kind != .audio } : formats.filter { $0.kind == .audio }
    }

    private func subtitle(for media: GrabbedMedia) -> String {
        if mode == .audio { return "Audio saja (.m4a)" }
        return media.audioURL != nil ? "Video + audio (digabung)" : "Satu file"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Tempel link YouTube", text: $link)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    HStack {
                        Button("Ambil format") { fetchFormats() }
                            .buttonStyle(.borderedProminent)
                            .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || loading)
                        if loading { ProgressView().controlSize(.small) }
                        Spacer()
                        Button("Tempel") {
                            if let pasted = UIPasteboard.general.string {
                                link = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                    }
                    Text("Tab Video buat .mp4 lengkap (gambar + suara), tab Musik buat .m4a saja. Format VP9/AV1 tidak ditawarkan — iPhone tidak bisa memutarnya (AVFoundation).")
                        .font(.caption).foregroundStyle(.secondary)
                    if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
                }
                if let title = videoTitle {
                    Section { Text(title).font(.subheadline).lineLimit(2) }
                }
                if !formats.isEmpty {
                    Section {
                        Picker("Mode", selection: $mode) {
                            ForEach(YTMode.allCases, id: \.self) { m in Text(m.rawValue).tag(m) }
                        }
                        .pickerStyle(.segmented)
                    }
                }
                if !formats.isEmpty {
                    Section("\(mode.rawValue) (\(shownFormats.count))") {
                        if shownFormats.isEmpty {
                            Text(mode == .video ? "Tidak ada format video untuk link ini." : "Tidak ada trek audio untuk video ini.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(shownFormats) { media in
                            HStack(spacing: 10) {
                                Image(systemName: "play.rectangle")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 32, height: 32)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(media.label).font(.subheadline).lineLimit(1)
                                    Text(subtitle(for: media))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if downloaded.contains(downloadKey(for: media)) {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                } else if busy.contains(downloadKey(for: media)) {
                                    VStack(alignment: .trailing, spacing: 2) {
                                        ProgressView(value: progress[downloadKey(for: media)] ?? 0).frame(width: 60)
                                        Text("\(Int((progress[downloadKey(for: media)] ?? 0) * 100))%").font(.caption2).foregroundStyle(.secondary)
                                    }
                                } else {
                                    Button("Unduh") { mode == .video ? downloadVideo(media) : downloadAudio(media) }
                                        .buttonStyle(.bordered).controlSize(.small)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("YouTube")
            .scrollContentBackground(.hidden)
            .background(Color.mdmBackground)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Tutup") { dismiss() } }
            }
        }
    }

    private func fetchFormats() {
        guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              let videoID = YouTubeExtraction.videoID(from: url) else {
            note = "Link YouTube tidak valid."
            return
        }
        loading = true
        note = ""
        formats = []
        videoTitle = nil
        Task {
            let rows = await YouTubeExtraction.formats(for: videoID)
            await MainActor.run {
                formats = rows
                videoTitle = rows.first?.videoTitle
                note = rows.isEmpty ? "Tidak ada format yang bisa diunduh (video mungkin dibatasi / khusus anak / butuh login)." : ""
                loading = false
            }
        }
    }

    private func bestAudioURL() -> String? {
        formats.first(where: { $0.audioURL != nil })?.audioURL
    }

    private func audioFileName(for media: GrabbedMedia) -> String {
        let stem = (fileName(for: media) as NSString).deletingPathExtension
        return stem + " (Audio).m4a"
    }

    /// Audio saja (.m4a): pakai trek audio yang sudah dipasangkan
    /// (format adaptif) — kalau videonya cuma punya format progresif,
    /// unduh filenya lalu ekstrak trek audionya saja.
    private func downloadAudio(_ media: GrabbedMedia) {
        guard !busy.contains(key(media, "a")) else { return }
        busy.insert(key(media, "a"))
        let name = store.uniqueDownloadFileName(audioFileName(for: media))
        let dest = store.downloadsDir.appendingPathComponent(name)
        let linkText = link
        Task {
            do {
                var poToken: String? = nil
                var videoID: String? = nil
                if let pageURL = URL(string: linkText), let vid = YouTubeExtraction.videoID(from: pageURL) {
                    videoID = vid
                    poToken = try? await PoTokenService.shared.token(for: vid)
                }
                if let audioString = media.audioURL ?? bestAudioURL(), let audioURL = URL(string: audioString) {
                    let file = try await MediaMuxer.downloadFile(url: audioURL, referer: linkText, userAgent: store.settings.userAgent, poToken: poToken, videoID: videoID, onProgress: { f in Task { @MainActor in progress[key(media, "a")] = f } })
                    try FileManager.default.moveItem(at: file, to: dest)
                } else if let videoURL = URL(string: media.url) {
                    let file = try await MediaMuxer.downloadFile(url: videoURL, referer: linkText, userAgent: store.settings.userAgent, poToken: poToken, videoID: videoID, onProgress: { f in Task { @MainActor in progress[key(media, "a")] = f } })
                    let asset = AVURLAsset(url: file)
                    guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                        throw NSError(domain: "MDM", code: -1, userInfo: [NSLocalizedDescriptionKey: "Tidak bisa mengekstrak audio."])
                    }
                    try await exporter.export(to: dest, as: .m4a)
                    try? FileManager.default.removeItem(at: file)
                } else {
                    throw NSError(domain: "MDM", code: -3, userInfo: [NSLocalizedDescriptionKey: "Tidak ada trek audio."])
                }
                await MainActor.run {
                    store.registerCompletedFile(at: dest, sourceURL: media.url, fileName: name)
                    downloaded.insert(key(media, "a"))
                    busy.remove(key(media, "a"))
                    note = "Tersimpan di Downloads: \(name)"
                }
            } catch {
                await MainActor.run {
                    note = "Gagal: \(error.localizedDescription)"
                    busy.remove(key(media, "a"))
                }
            }
        }
    }

    private func fileName(for media: GrabbedMedia) -> String {
        let base = (media.videoTitle ?? "youtube").trimmingCharacters(in: .whitespacesAndNewlines)
        let quality = media.label.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? ""
        let raw = quality.isEmpty ? base : base + " " + quality
        let clean = raw.replacingOccurrences(of: "[\\\\/:*?\"<>|]", with: "_", options: .regularExpression)
        return clean.isEmpty ? "youtube.mp4" : clean + ".mp4"
    }

    private func downloadVideo(_ media: GrabbedMedia) {
        guard let videoURL = URL(string: media.url), !busy.contains(key(media, "v")) else { return }
        busy.insert(key(media, "v"))
        let name = store.uniqueDownloadFileName(fileName(for: media))
        let dest = store.downloadsDir.appendingPathComponent(name)
        let linkText = link
        Task {
            do {
                var poToken: String? = nil
                var videoID: String? = nil
                if let pageURL = URL(string: linkText), let vid = YouTubeExtraction.videoID(from: pageURL) {
                    videoID = vid
                    poToken = try? await PoTokenService.shared.token(for: vid)
                }
                if let audioString = media.audioURL, let audioURL = URL(string: audioString) {
                    let vFile = try await MediaMuxer.downloadFile(url: videoURL, referer: linkText, userAgent: store.settings.userAgent, poToken: poToken, videoID: videoID, onProgress: { f in Task { @MainActor in progress[key(media, "v")] = 0.5 * f } })
                    let aFile = try await MediaMuxer.downloadFile(url: audioURL, referer: linkText, userAgent: store.settings.userAgent, poToken: poToken, videoID: videoID, onProgress: { f in Task { @MainActor in progress[key(media, "v")] = 0.5 + 0.5 * f } })
                    await MainActor.run { progress[key(media, "v")] = 1.0 }
                    try await MediaMuxer.muxOrTranscode(videoFile: vFile, audioFile: aFile, outputFile: dest)
                    try? FileManager.default.removeItem(at: vFile)
                    try? FileManager.default.removeItem(at: aFile)
                } else {
                    let file = try await MediaMuxer.downloadFile(url: videoURL, referer: linkText, userAgent: store.settings.userAgent, poToken: poToken, videoID: videoID, onProgress: { f in Task { @MainActor in progress[key(media, "v")] = f } })
                    try FileManager.default.moveItem(at: file, to: dest)
                }
                await MainActor.run {
                    store.registerCompletedFile(at: dest, sourceURL: media.url, fileName: name)
                    downloaded.insert(key(media, "v"))
                    busy.remove(key(media, "v"))
                    note = "Tersimpan di Downloads: \(name)"
                }
            } catch {
                await MainActor.run {
                    note = "Gagal: \(error.localizedDescription)"
                    busy.remove(key(media, "v"))
                }
            }
        }
    }
}
