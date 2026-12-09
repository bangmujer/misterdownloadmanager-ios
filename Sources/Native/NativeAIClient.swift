import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import ZIPFoundation

// MARK: - Klien AI native (slice 4)
//
// Diekstrak dari Sources/Browser/BrowserAI.swift (iOS) — provider,
// Keychain, lampiran, dan klien streaming chat/completions. Yang TIDAK
// ikut (sisa, lihat laporan slice 4):
// - askChatWithTools / mode agen (AgentToolRunner butuh DownloadStore —
//   tab, download, dan sesi browser native belum ada; itu urusan slice 3);
// - ask() satu pertanyaan + halaman (butuh teks halaman dari tab browser);
// - lampiran video (frame sampler + transkrip AVFoundation/Speech);
// - suara (SpeechTranscriber, MisterAISpeaker).
// generateImage tetap ada (ChatGPT Images API, tanpa dependensi iOS).
// API key disimpan di Keychain (KeychainHelper, service yang sama dengan
// iOS — satu Mac, satu Keychain). Provider/model/endpoint disimpan di
// UserDefaults oleh NativeAIView (pengganti browserSettings di
// DownloadStore yang tidak ada di target native).

enum AIProvider: String, CaseIterable, Identifiable {
    case gemini = "Gemini"
    case chatgpt = "ChatGPT"
    case claude = "Claude"
    case balitech = "Balitech"
    case custom = "Custom"
    case meta = "Muse"

    /// Balitech's fixed gateway base URL — unlike Custom, the
    /// endpoint is not user-editable.
    static let balitechBaseURL = "https://balitechsolution.com/v3"

    /// One entry of the Balitech catalog (verified 2026-11-24 at
    /// https://balitechsolution.com/katalog-model/: 30 active models).
    /// The site states no per-model capability labels, so every entry
    /// is offered as a chat/completions model with no embeddings,
    /// vision, or image claims.
    struct BalitechModel: Hashable {
        let id: String
        let name: String
    }

    static let balitechModels: [BalitechModel] = [
        BalitechModel(id: "bt/deepseek-v4-flash", name: "DeepSeek V4 Flash"),
        BalitechModel(id: "bt/deepseek-v4-pro", name: "DeepSeek V4 Pro"),
        BalitechModel(id: "bt/deepseek-v4.1-flash", name: "DeepSeek V4.1 Flash"),
        BalitechModel(id: "bt/ernie-5.5-flash-preview", name: "ERNIE 5.5 Flash Preview"),
        BalitechModel(id: "bt/exaone-v2.5", name: "EXAONE v2.5"),
        BalitechModel(id: "bt/gemini-3.8-flash", name: "Gemini 3.8 Flash"),
        BalitechModel(id: "bt/glm-5.3-flash", name: "GLM-5.3 Flash"),
        BalitechModel(id: "bt/gpt-5.6-luna", name: "GPT 5.6 Luna"),
        BalitechModel(id: "bt/gpt-5.6-sol", name: "GPT 5.6 Sol"),
        BalitechModel(id: "bt/gpt-5.6-terra", name: "GPT 5.6 Terra"),
        BalitechModel(id: "bt/gpt-6-astra", name: "GPT 6 Astra"),
        BalitechModel(id: "bt/gpt-6-luna", name: "GPT 6 Luna"),
        BalitechModel(id: "bt/gpt-6-sol", name: "GPT 6 Sol"),
        BalitechModel(id: "bt/grok-4.7", name: "Grok 4.7"),
        BalitechModel(id: "bt/hy4-flash", name: "Hunyuan 4 Flash"),
        BalitechModel(id: "bt/kimi-k2.5", name: "Kimi K2.5"),
        BalitechModel(id: "bt/kimi-k3", name: "Kimi K3"),
        BalitechModel(id: "bt/ling-3.2-flash", name: "Ling 3.2 Flash"),
        BalitechModel(id: "bt/longcat-2.5", name: "LongCat 2.5"),
        BalitechModel(id: "bt/mercury-3", name: "Mercury 3"),
        BalitechModel(id: "bt/minimax-m3", name: "Minimax M3"),
        BalitechModel(id: "bt/minimax-m3.1-flash", name: "MiniMax M3.1 Flash"),
        BalitechModel(id: "bt/nemotron-3.5-super-vl", name: "Nemotron 3.5 Super VL"),
        BalitechModel(id: "bt/nex-n2.6", name: "Nex N2.6"),
        BalitechModel(id: "bt/qwen3.8-flash", name: "Qwen 3.8 Flash"),
        BalitechModel(id: "bt/qwen3.8-max", name: "Qwen 3.8 Max"),
        BalitechModel(id: "bt/qwen-4-max", name: "Qwen 4 Max"),
        BalitechModel(id: "bt/qwen3.8-27b", name: "Qwen3.8 27B"),
        BalitechModel(id: "bt/sensenova-6.8-flash", name: "SenseNova 6.8 Flash"),
        BalitechModel(id: "bt/step-5-preview", name: "Step 5 Preview"),
    ]

    /// Picker tag for the "type it yourself" row. Never stored as a
    /// model: when the stored model is not a catalog slug, the picker
    /// shows this row and the text field stays visible.
    static let balitechCustomTag = "__kustom__"

    static func isBalitechCatalogModel(_ id: String) -> Bool {
        balitechModels.contains(where: { $0.id == id })
    }

    /// Picker selection for the Balitech model dropdown: a catalog
    /// slug selects its row, anything else selects "Kustom…".
    static func balitechModelPickerBinding(model: Binding<String>) -> Binding<String> {
        Binding(
            get: { isBalitechCatalogModel(model.wrappedValue) ? model.wrappedValue : balitechCustomTag },
            set: { if $0 != balitechCustomTag { model.wrappedValue = $0 } }
        )
    }

    /// General-purpose Gemini chat/text models from Google's model
    /// list (https://aistudio.google.com/docs/models, verified
    /// 2026-11-24). Only models for the generateContent endpoint are
    /// listed: Live, TTS, image, video, embedding, music, robotics
    /// and research models use different APIs and would fail on
    /// streamGenerateContent, so they stay reachable only through
    /// the "Kustom…" row. Retired and deprecated models
    /// (gemini-2.0-flash, gemini-2.5-flash, gemini-2.5-pro) are
    /// excluded.
    struct GeminiModel: Hashable {
        let id: String
        let name: String
    }

    static let geminiModels: [GeminiModel] = [
        GeminiModel(id: "gemini-4-carbon", name: "Gemini 4 Carbon"),
        GeminiModel(id: "gemini-4-neon", name: "Gemini 4 Neon"),
        GeminiModel(id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen"),
        GeminiModel(id: "gemini-4-argon", name: "Gemini 4 Argon"),
        GeminiModel(id: "gemini-3.8-flash", name: "Gemini 3.8 Flash"),
        GeminiModel(id: "gemini-3.6-flash", name: "Gemini 3.6 Flash"),
        GeminiModel(id: "gemini-3.5-flash-lite", name: "Gemini 3.5 Flash-Lite"),
        GeminiModel(id: "gemini-3.1-flash-lite", name: "Gemini 3.1 Flash-Lite"),
        GeminiModel(id: "gemini-3.1-pro-preview", name: "Gemini 3.1 Pro"),
        GeminiModel(id: "gemini-3-flash-preview", name: "Gemini 3 Flash"),
        GeminiModel(id: "gemini-2.5-flash-lite", name: "Gemini 2.5 Flash-Lite"),
    ]

    /// Picker tag for the "type it yourself" row. Never stored as a
    /// model: when the stored model is not a catalog id, the picker
    /// shows this row and the text field stays visible.
    static let geminiCustomTag = "__kustom__"

    static func isGeminiCatalogModel(_ id: String) -> Bool {
        geminiModels.contains(where: { $0.id == id })
    }

    /// Picker selection for the Gemini model dropdown: a catalog id
    /// selects its row, anything else selects "Kustom…".
    static func geminiModelPickerBinding(model: Binding<String>) -> Binding<String> {
        Binding(
            get: { isGeminiCatalogModel(model.wrappedValue) ? model.wrappedValue : geminiCustomTag },
            set: { if $0 != geminiCustomTag { model.wrappedValue = $0 } }
        )
    }

    /// Current ChatGPT chat/reasoning models from OpenAI's model
    /// catalog (https://developers.openai.com/api/docs/models/all,
    /// verified 2026-11-24). Only models served on the Chat
    /// Completions API are listed: image, realtime/audio,
    /// moderation, embedding, cyber, restricted and open-weight
    /// models are excluded, as are deprecated/shut-down ones
    /// (gpt-4o, gpt-4o-mini, gpt-5, o3, ...). The "Kustom…" row
    /// keeps any other id reachable by typing.
    struct ChatGPTModel: Hashable {
        let id: String
        let name: String
    }

    static let chatgptModels: [ChatGPTModel] = [
        ChatGPTModel(id: "gpt-6.2-astra", name: "GPT-6.2 Astra"),
        ChatGPTModel(id: "gpt-6.2-sol", name: "GPT-6.2 Sol"),
        ChatGPTModel(id: "gpt-6.1-terra", name: "GPT-6.1 Terra"),
        ChatGPTModel(id: "gpt-6-luna", name: "GPT-6 Luna"),
        ChatGPTModel(id: "gpt-6-astra", name: "GPT-6 Astra"),
        ChatGPTModel(id: "gpt-6.1-sol", name: "GPT-6.1 Sol"),
        ChatGPTModel(id: "gpt-6-sol", name: "GPT-6 Sol"),
        ChatGPTModel(id: "gpt-5.6-sol", name: "GPT-5.6 Sol"),
        ChatGPTModel(id: "gpt-5.6-terra", name: "GPT-5.6 Terra"),
        ChatGPTModel(id: "gpt-5.6-luna", name: "GPT-5.6 Luna"),
        ChatGPTModel(id: "gpt-5.5", name: "GPT-5.5"),
        ChatGPTModel(id: "gpt-5.5-pro", name: "GPT-5.5 Pro"),
        ChatGPTModel(id: "gpt-5.4", name: "GPT-5.4"),
        ChatGPTModel(id: "gpt-5.4-pro", name: "GPT-5.4 Pro"),
        ChatGPTModel(id: "gpt-5.4-mini", name: "GPT-5.4 Mini"),
        ChatGPTModel(id: "gpt-5.2", name: "GPT-5.2"),
        ChatGPTModel(id: "gpt-5.2-pro", name: "GPT-5.2 Pro"),
    ]

    static let chatgptCustomTag = "__kustom__"

    static func isChatGPTCatalogModel(_ id: String) -> Bool {
        chatgptModels.contains(where: { $0.id == id })
    }

    static func chatgptModelPickerBinding(model: Binding<String>) -> Binding<String> {
        Binding(
            get: { isChatGPTCatalogModel(model.wrappedValue) ? model.wrappedValue : chatgptCustomTag },
            set: { if $0 != chatgptCustomTag { model.wrappedValue = $0 } }
        )
    }

    /// Current Claude models from Anthropic's model list
    /// (https://platform.claude.com/docs/en/models/overview, verified
    /// 2026-11-24): latest, specialized and still-Active legacy
    /// models. All Claude models are text/chat models on the
    /// Messages API. Deprecated (Opus/Sonnet 4.5) and retired
    /// models (Opus/Sonnet 4, 4.1, Claude 3.x) are excluded.
    struct ClaudeModel: Hashable {
        let id: String
        let name: String
    }

    static let claudeModels: [ClaudeModel] = [
        ClaudeModel(id: "claude-opus-5-5", name: "Claude Opus 5.5"),
        ClaudeModel(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5"),
        ClaudeModel(id: "claude-haiku-5-5", name: "Claude Haiku 5.5"),
        ClaudeModel(id: "claude-fable-5-2", name: "Claude Fable 5.2"),
        ClaudeModel(id: "claude-mythos-5-2", name: "Claude Mythos 5.2"),
        ClaudeModel(id: "claude-fable-5-1", name: "Claude Fable 5.1"),
        ClaudeModel(id: "claude-mythos-5-1", name: "Claude Mythos 5.1"),
        ClaudeModel(id: "claude-fable-5", name: "Claude Fable 5"),
        ClaudeModel(id: "claude-mythos-5", name: "Claude Mythos 5"),
        ClaudeModel(id: "claude-opus-5", name: "Claude Opus 5"),
        ClaudeModel(id: "claude-opus-4-8", name: "Claude Opus 4.8"),
        ClaudeModel(id: "claude-opus-4-7", name: "Claude Opus 4.7"),
        ClaudeModel(id: "claude-opus-4-6", name: "Claude Opus 4.6"),
        ClaudeModel(id: "claude-sonnet-5", name: "Claude Sonnet 5"),
        ClaudeModel(id: "claude-sonnet-4-6", name: "Claude Sonnet 4.6"),
        ClaudeModel(id: "claude-haiku-4-5", name: "Claude Haiku 4.5"),
    ]

    static let claudeCustomTag = "__kustom__"

    static func isClaudeCatalogModel(_ id: String) -> Bool {
        claudeModels.contains(where: { $0.id == id })
    }

    static func claudeModelPickerBinding(model: Binding<String>) -> Binding<String> {
        Binding(
            get: { isClaudeCatalogModel(model.wrappedValue) ? model.wrappedValue : claudeCustomTag },
            set: { if $0 != claudeCustomTag { model.wrappedValue = $0 } }
        )
    }

    /// Current OpenAI image models from the model catalog
    /// (verified 2026-11-24) for the Images API. Older image models
    /// (gpt-image-1, DALL-E) are deprecated/shut down.
    static let chatgptImageModels: [ChatGPTModel] = [
        ChatGPTModel(id: "gpt-image-2.6-sunburst", name: "GPT Image 2.6 Sunburst"),
        ChatGPTModel(id: "gpt-image-2.6-flare", name: "GPT Image 2.6 Flare"),
        ChatGPTModel(id: "gpt-image-2.5-sunburst", name: "GPT Image 2.5 Sunburst"),
        ChatGPTModel(id: "gpt-image-2.5-flare", name: "GPT Image 2.5 Flare"),
    ]

    var id: String { rawValue }
    var displayName: String { rawValue }

    var needsKey: Bool { self != .meta }

    var defaultModel: String {
        switch self {
        case .gemini: return "gemini-3.8-flash"
        case .chatgpt: return "gpt-6-luna"
        case .claude: return "claude-haiku-4-5"
        case .balitech: return "bt/deepseek-v4.1-flash"
        case .custom: return "deepseek-v4.1-flash"
        case .meta: return ""
        }
    }

    var keyURL: String? {
        switch self {
        case .gemini: return "https://aistudio.google.com/apikey"
        case .chatgpt: return "https://platform.openai.com/api-keys"
        case .claude: return "https://console.anthropic.com/settings/keys"
        case .balitech: return "https://console.balitechsolution.com"
        case .custom: return nil
        case .meta: return nil
        }
    }

    var keyInfo: String {
        switch self {
        case .gemini: return "Gratis (ada limit harian) — ambil di Google AI Studio."
        case .chatgpt: return "Berbayar — butuh saldo di akun OpenAI."
        case .claude: return "Berbayar — butuh saldo di akun Anthropic."
        case .balitech: return "Gateway Balitechsolution (format OpenAI) — endpoint sudah diatur, isi model dan API key di bawah. Hanya request teks; gambar ditolak gateway-nya."
        case .custom: return "Endpoint sendiri yang kompatibel dengan OpenAI (format chat/completions). Isi URL dasar, model, dan API key di bawah."
        case .meta: return "Meta tidak menyediakan API publik untuk asisten Meta AI."
        }
    }
}

// MARK: - Keychain storage for API keys (never in the settings JSON file)

enum KeychainHelper {
    static let service = "com.bangmujer.mjrbrowser.ai-keys"

    static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(account: String, value: String) -> Bool {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess {
            let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            // Best-effort: ketatkan aksesibilitas item lama juga
            // (AfterFirstUnlockThisDeviceOnly, audit v1.2.46 M6).
            SecItemUpdate(query as CFDictionary, [kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary)
            if status != errSecSuccess {
                MJRLog("[KEY] simpan kunci AI gagal status=\(status)")
                return false
            }
            return true
        } else {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let status = SecItemAdd(add as CFDictionary, nil)
            if status != errSecSuccess {
                MJRLog("[KEY] simpan kunci AI gagal status=\(status)")
                return false
            }
            return true
        }
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// A single attachment held in memory for one question — never written
/// to settings. Images are downscaled and re-encoded as JPEG for
/// vision-capable models; text files are read as text into the prompt;
/// PDFs go to the model as base64 documents where the provider supports
/// them; anything else reaches the model as name, type and size only.
/// Chat sessions persist attachments up to 2 MB with their history;
/// larger ones keep only name/type/size.
struct AIAttachment: Equatable, Codable {
    var fileName: String
    var mimeType: String
    var data: Data
    var isImage: Bool
    /// Sampled frames of a video attachment (JPEG thumbnails), one per
    /// segment, so the model can "watch" the video. The video bytes
    /// themselves are NOT kept: only these frames ride in the request.
    /// Defaulted so attachments saved before video support still decode.
    var videoFrames: [Data] = []
    var videoDurationSeconds: Double = 0
    /// Transcript of the video's audio track (first 90 seconds), when
    /// speech recognition could produce one. Plain text, so it reaches
    /// the model even on gateways that reject image parts.
    var videoTranscript: String = ""
    /// Original video file size, for the chip label (data stays empty
    /// for videos).
    var videoByteCount: Int = 0

    var displaySize: String {
        let bytes = isVideo ? videoByteCount : data.count
        let size: String
        let kb = Double(bytes) / 1024
        if kb < 1024 { size = String(format: "%.0f KB", kb) }
        else { size = String(format: "%.1f MB", kb / 1024) }
        if isVideo, videoDurationSeconds > 0 {
            return "\(size) · \(Self.formatDuration(videoDurationSeconds))"
        }
        return size
    }

    var isPDF: Bool { mimeType == "application/pdf" }

    var isVideo: Bool {
        mimeType.hasPrefix("video/") || Self.videoExtensions.contains((fileName as NSString).pathExtension.lowercased())
    }

    static func isVideoFile(fileName: String) -> Bool {
        videoExtensions.contains((fileName as NSString).pathExtension.lowercased())
    }

    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "mpeg", "mpg"]

    /// Image parts the model sees for this attachment: the photo
    /// itself, or one frame per video segment.
    var visualParts: [(mimeType: String, data: Data)] {
        if isImage { return [(mimeType, data)] }
        if isVideo { return videoFrames.map { ("image/jpeg", $0) } }
        return []
    }

    /// The note appended to the message text for a video: segment
    /// timestamps (so the frames carry times) plus the audio
    /// transcript when one was produced.
    var videoSegmentNote: String {
        var lines = ["Lampiran video \(fileName) (durasi \(Self.formatDuration(videoDurationSeconds)))."]
        let segmentCount = videoFrames.count
        if videoDurationSeconds > 0, segmentCount > 0 {
            let segLen = videoDurationSeconds / Double(segmentCount)
            lines.append("Video dibagi \(segmentCount) segmen; satu frame dari tiap segmen terlampir sebagai gambar:")
            for i in 0..<segmentCount {
                let start = Self.formatDuration(Double(i) * segLen)
                let end = Self.formatDuration(Double(i + 1) * segLen)
                lines.append("- Segmen \(i + 1): \(start)–\(end)")
            }
            lines.append("Jelaskan isi tiap segmen dengan waktunya.")
        } else {
            lines.append("Frame video terlampir sebagai gambar — jelaskan isinya.")
        }
        if !videoTranscript.isEmpty {
            lines.append("Transkrip audio (90 detik pertama):\n\(videoTranscript)")
        }
        return lines.joined(separator: "\n")
    }

    static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }

    var isZip: Bool {
        mimeType == "application/zip" || (fileName as NSString).pathExtension.lowercased() == "zip"
    }

    /// Readable text for the prompt, or nil for images, PDFs and binary
    /// files. Extension-less text and code files are covered by the
    /// UTF-8 decode + NUL check, not by the MIME type alone. ZIP
    /// files are unpacked in memory and their text/code entries are
    /// concatenated, so "jelaskan lampiran ini" on a .zip actually
    /// reaches the model as content instead of only a file name.
    var readableText: String? {
        if isImage || isPDF { return nil }
        if isZip { return zipTextContents() }
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else { return nil }
        if text.count > 60_000 { return String(text.prefix(60_000)) + "\n... (dipotong — file lebih panjang dari ini)" }
        return text
    }

    /// Text/code entries of a ZIP, bounded like a plain text file:
    /// at most 100 entries, 256 KB per entry, 60.000 characters
    /// total — the same ceiling as a single text attachment, so a
    /// normal-size ZIP is never cut. Binary entries and entries that
    /// fail to decode are skipped; a ZIP with no readable entries
    /// yields nil and the caller falls back to the name-and-size note.
    private func zipTextContents() -> String? {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mjr-zip-\(UUID().uuidString).zip")
        do {
            try data.write(to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let archive = try Archive(url: tmp, accessMode: .read)
            var out = ""
            var count = 0
            for entry in archive {
                guard count < 100 else { break }
                guard entry.type == .file,
                      entry.uncompressedSize > 0,
                      entry.uncompressedSize <= 256_000 else { continue }
                var entryData = Data()
                do {
                    _ = try archive.extract(entry) { chunk in entryData.append(chunk) }
                } catch { continue }
                guard let text = String(data: entryData, encoding: .utf8),
                      !text.contains("\0") else { continue }
                count += 1
                out += "\n=== \(entry.path) ===\n" + text
                if out.count > 60_000 {
                    out = String(out.prefix(60_000)) + "\n... (dipotong — isi ZIP lebih panjang dari ini)"
                    break
                }
            }
            guard count > 0 else { return nil }
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }

    static func fromPickedData(fileName: String, data: Data) -> AIAttachment {
        // Videos never ride as raw bytes: they go through the async
        // frame sampler (fromVideoData/fromVideoFile). A video that
        // reaches here anyway becomes a placeholder with only its
        // size, so multi-megabyte video bytes never land in the
        // persisted chat JSON.
        if isVideoFile(fileName: fileName) {
            let mime = UTType(filenameExtension: (fileName as NSString).pathExtension)?.preferredMIMEType ?? "video/mp4"
            return AIAttachment(fileName: fileName, mimeType: mime, data: Data(), isImage: false, videoByteCount: data.count)
        }
        if let image = NSImage(data: data) {
            return AIAttachment(fileName: fileName, mimeType: "image/jpeg", data: downscaledJPEG(image), isImage: true)
        }
        let ext = (fileName as NSString).pathExtension.lowercased()
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        return AIAttachment(fileName: fileName, mimeType: mime, data: data, isImage: false)
    }

    /// Downscale foto ke JPEG (pengganti downscaledJPEG(UIImage) di iOS):
    /// sisi terpanjang maks 1024px, kualitas 0.8 — supaya lampiran gambar
    /// tidak membengkak di request maupun di JSON chat tersimpan.
    private static func downscaledJPEG(_ image: NSImage) -> Data {
        let maxSide: CGFloat = 1024
        var size = image.size
        let longest = max(size.width, size.height)
        if longest > maxSide {
            let scale = maxSide / longest
            size = NSSize(width: size.width * scale, height: size.height * scale)
        }
        let resized = NSImage(size: size)
        resized.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: size))
        resized.unlockFocus()
        guard let tiff = resized.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
            return Data()
        }
        return jpeg
    }
}

// MARK: - Klien streaming chat

enum NativeAIClient {
    /// Multi-turn chat for the dedicated AI tab: the whole recent
    /// history (roles "user"/"assistant", oldest first) is sent, so the
    /// model keeps context across turns. Same streaming path as `ask`.
    /// The Ask AI sheet reuses this for follow-up questions, passing
    /// the page context as the system prompt. Returns the streaming
    /// task so the caller can stop it (the sheet's Stop button).
    @discardableResult
    @MainActor
    static func askChat(provider: AIProvider, model: String, apiKey: String, endpoint: String = "",
                        attachment: AIAttachment? = nil,
                        messages: [(role: String, text: String)],
                        systemPrompt: String? = nil,
                        onToken: @escaping (String) -> Void,
                        onDone: @escaping (String?) -> Void,
                        onUsage: ((AIUsage) -> Void)? = nil) -> Task<Void, Never> {
        guard let request = makeChatRequest(provider: provider, model: model, apiKey: apiKey, endpoint: endpoint, attachment: attachment, messages: messages, systemPrompt: systemPrompt) else {
            onDone("Tidak bisa membuat permintaan untuk \(provider.displayName).")
            return Task {}
        }
        return stream(request: request, provider: provider, onToken: onToken, onDone: onDone, onUsage: onUsage)
    }

    /// Image generation for the ChatGPT provider only: the OpenAI
    /// Images API. Other providers cannot generate images from this
    /// app, and the Balitech gateway rejects image content outright.
    @MainActor
    static func generateImage(prompt: String, model: String, size: String, apiKey: String,
                              onDone: @escaping (Data?, String?) -> Void) -> Task<Void, Never> {
        // Task @MainActor: onDone bukan @Sendable (closure view yang
        // menyentuh @State) — Task biasa menolak menangkapnya di Swift 6.
        // Closure @MainActor itu sendiri Sendable, jadi ini legal; kerja
        // jaringan tetap suspend di await, tidak memblokir MainActor.
        Task { @MainActor in
            var request = URLRequest(url: URL(string: "https://api.openai.com/v1/images/generations")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 120
            let body: [String: Any] = ["model": model, "prompt": prompt, "size": size, "n": 1, "response_format": "b64_json"]
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    await MainActor.run { onDone(nil, "Respons tidak dikenal dari OpenAI.") }
                    return
                }
                guard (200..<300).contains(http.statusCode) else {
                    let snippet = String((String(data: data, encoding: .utf8) ?? "").prefix(300))
                    await MainActor.run { onDone(nil, "Error HTTP \(http.statusCode) dari OpenAI: \(snippet)") }
                    return
                }
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let items = json["data"] as? [[String: Any]],
                      let first = items.first,
                      let b64 = first["b64_json"] as? String,
                      let imageData = Data(base64Encoded: b64) else {
                    await MainActor.run { onDone(nil, "OpenAI tidak mengembalikan gambar.") }
                    return
                }
                await MainActor.run { onDone(imageData, nil) }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run { onDone(nil, error.localizedDescription) }
            }
        }
    }

    private static func textWithAttachmentNote(_ text: String, attachment: AIAttachment?, mediaAttached: Bool) -> String {
        guard let attachment else { return text }
        // A video's segment timestamps + transcript must ride in the
        // text itself even though its frames ride as media parts:
        // frames alone carry no times.
        if attachment.isVideo {
            return text + "\n\n" + attachment.videoSegmentNote
        }
        guard !mediaAttached else { return text }
        if let readable = attachment.readableText {
            return text + "\n\nLampiran file \(attachment.fileName):\n\(readable)"
        }
        return text + "\n[Lampiran: file \(attachment.fileName) (\(attachment.mimeType), \(attachment.displaySize))]"
    }

    /// The system prompt for multi-turn chat. `systemPrompt`
    /// overrides the generic any-topic prompt.
    private static func chatSystemPrompt(_ systemPrompt: String?) -> String {
        systemPrompt ?? "Kamu adalah asisten AI serba bisa. Jawablah pertanyaan apa pun tentang topik apa pun, tanpa batasan topik — tidak terbatas pada aplikasi ini. Jawablah dalam bahasa yang sama dengan pesan pengguna, ringkas tapi lengkap."
    }

    /// History messages in the OpenAI chat/completions shape. The
    /// newest message carries the attachment as a media part when it
    /// is an image or PDF; older attachments ride as name notes (the
    /// caller folds those into the history text).
    private static func openAIHistoryMessages(recent: [(role: String, text: String)], lastText: String, media: AIAttachment?) -> [[String: Any]] {
        let lastIndex = max(0, recent.count - 1)
        return recent.enumerated().map { idx, msg -> [String: Any] in
            if idx == lastIndex, let media {
                let content: [[String: Any]]
                if media.isImage || media.isVideo {
                    // A photo rides as one image part; a video as one
                    // image part per sampled segment frame.
                    content = [["type": "text", "text": lastText]]
                        + media.visualParts.map { part in
                            ["type": "image_url", "image_url": ["url": "data:\(part.mimeType);base64,\(part.data.base64EncodedString())"]]
                        }
                } else {
                    content = [
                        ["type": "text", "text": lastText],
                        ["type": "file", "file": ["filename": media.fileName, "file_data": "data:application/pdf;base64,\(media.data.base64EncodedString())"]],
                    ]
                }
                return ["role": msg.role, "content": content]
            }
            return ["role": msg.role, "content": idx == lastIndex ? lastText : msg.text]
        }
    }

    /// POSTs to an OpenAI chat/completions URL (OpenAI itself, a
    /// Custom base URL, or the fixed Balitech gateway).
    private static func makeOpenAIChatRequest(provider: AIProvider, model: String, apiKey: String, endpoint: String, apiMessages: [[String: Any]]) -> URLRequest? {
        let urlString: String
        if provider == .custom {
            guard let url = chatCompletionsURL(baseURL: endpoint) else { return nil }
            urlString = url.absoluteString
        } else if provider == .balitech {
            guard let url = chatCompletionsURL(baseURL: AIProvider.balitechBaseURL) else { return nil }
            urlString = url.absoluteString
        } else {
            urlString = "https://api.openai.com/v1/chat/completions"
        }
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["model": model, "stream": true, "messages": apiMessages,
                                    // Ask for the final chunk's `usage` object: without
                                    // this, streamed OpenAI-shape responses carry no
                                    // token counts at all.
                                    "stream_options": ["include_usage": true]]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return req
    }

    private static func makeChatRequest(provider: AIProvider, model: String, apiKey: String, endpoint: String, attachment: AIAttachment?, messages: [(role: String, text: String)], systemPrompt: String? = nil) -> URLRequest? {
        let system = chatSystemPrompt(systemPrompt)
        let recent = Array(messages.suffix(20))
        let media = attachment.flatMap { $0.isImage || $0.isPDF || $0.isVideo ? $0 : nil }
        let lastText = textWithAttachmentNote(recent.last?.text ?? "", attachment: attachment, mediaAttached: media != nil)
        let lastIndex = max(0, recent.count - 1)
        switch provider {
        case .gemini:
            guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):streamGenerateContent?alt=sse&key=\(apiKey)") else { return nil }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let contents: [[String: Any]] = recent.enumerated().map { idx, msg -> [String: Any] in
                var parts: [[String: Any]] = [["text": idx == lastIndex ? lastText : msg.text]]
                if idx == lastIndex, let media {
                    if media.isImage || media.isVideo {
                        for part in media.visualParts {
                            parts.append(["inline_data": ["mime_type": part.mimeType, "data": part.data.base64EncodedString()]])
                        }
                    } else {
                        parts.append(["inline_data": ["mime_type": media.mimeType, "data": media.data.base64EncodedString()]])
                    }
                }
                return ["role": msg.role == "assistant" ? "model" : "user", "parts": parts]
            }
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "systemInstruction": ["parts": [["text": system]]],
                "contents": contents,
            ])
            return req
        case .chatgpt, .custom, .balitech:
            // Same OpenAI chat/completions shape as makeRequest; Custom
            // points it at the user's own base URL, Balitech at the
            // fixed Balitechsolution gateway.
            let apiMessages: [[String: Any]] = [["role": "system", "content": system]]
                + openAIHistoryMessages(recent: recent, lastText: lastText, media: media)
            return makeOpenAIChatRequest(provider: provider, model: model, apiKey: apiKey, endpoint: endpoint, apiMessages: apiMessages)
        case .claude:
            guard let url = URL(string: "https://api.anthropic.com/v1/messages") else { return nil }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "model": model, "max_tokens": 2048, "stream": true,
                "system": system,
                "messages": recent.enumerated().map { idx, msg -> [String: Any] in
                    if idx == lastIndex, let media {
                        let content: [[String: Any]]
                        if media.isImage || media.isVideo {
                            content = media.visualParts.map { part in
                                ["type": "image", "source": ["type": "base64", "media_type": part.mimeType, "data": part.data.base64EncodedString()]]
                            } + [["type": "text", "text": lastText]]
                        } else {
                            content = [
                                ["type": "document", "source": ["type": "base64", "media_type": "application/pdf", "data": media.data.base64EncodedString()]],
                                ["type": "text", "text": lastText],
                            ]
                        }
                        return ["role": msg.role, "content": content]
                    }
                    return ["role": msg.role, "content": idx == lastIndex ? lastText : msg.text]
                },
            ])
            return req
        case .meta:
            return nil
        }
    }

    /// Accepts a base URL ("https://host/v3", trailing slash tolerated)
    /// or a full chat/completions URL, and returns the URL to POST to.
    private static func chatCompletionsURL(baseURL: String) -> URL? {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty else { return nil }
        if base.hasSuffix("/chat/completions") { return URL(string: base) }
        return URL(string: base + "/chat/completions")
    }

    @discardableResult
    @MainActor
    private static func stream(request: URLRequest, provider: AIProvider,
                               onToken: @escaping (String) -> Void,
                               onDone: @escaping (String?) -> Void,
                               onUsage: ((AIUsage) -> Void)? = nil) -> Task<Void, Never> {
        // Task @MainActor — alasan sama seperti generateImage: onToken /
        // onDone / onUsage bukan @Sendable (closure view + pendingUsage
        // yang dipakai bersama), tapi closure @MainActor itu Sendable.
        Task { @MainActor in
            // Token usage accumulates from the usage chunks (the final
            // chunk for OpenAI/Gemini, start+delta events for Claude)
            // and is delivered just before onDone, even for a stopped
            // stream, so a partial answer keeps its numbers.
            var runningUsage = AIUsage()
            // finish runs on the MainActor (the enclosing Task is
            // @MainActor), so usage is delivered before onDone, in
            // order, and the caller can stamp the duration onto the
            // usage in onDone. No inner Task hop: a local func does not
            // inherit the Task's isolation, so its Task would capture
            // onUsage/onDone as task-isolated values (Swift 6 error).
            @MainActor func finish(_ error: String?) {
                let usage = runningUsage.hasData ? runningUsage : nil
                if let usage { onUsage?(usage) }
                onDone(error)
            }
            do {
                let (bytes, response) = try await URLSession.shared.bytes(for: request)
                guard let http = response as? HTTPURLResponse else {
                    await MainActor.run { onDone("Respons tidak dikenal dari \(provider.displayName).") }
                    return
                }
                guard (200..<300).contains(http.statusCode) else {
                    if http.statusCode == 413 {
                        await MainActor.run { onDone("Lampiran terlalu besar untuk server \(provider.displayName) (HTTP 413 — badan request melebihi batas gateway). Coba kirim foto/file yang lebih kecil.") }
                        return
                    }
                    var body = ""
                    for try await line in bytes.lines { body += line + "\n" }
                    let snippet = String(body.prefix(300))
                    await MainActor.run { onDone("Error HTTP \(http.statusCode) dari \(provider.displayName): \(snippet)") }
                    return
                }
                for try await line in bytes.lines {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    guard trimmed.hasPrefix("data:") else { continue }
                    let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if payload == "[DONE]" { break }
                    guard let data = payload.data(using: .utf8),
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    if let chunkUsage = AIUsage.chunkUsage(provider: provider, json: json) {
                        runningUsage.absorb(chunkUsage)
                    }
                    guard let text = extractDelta(provider: provider, json: json),
                          !text.isEmpty else { continue }
                    let token = text
                    await MainActor.run { onToken(token) }
                }
                finish(nil)
            } catch {
                // A cancelled stream (the sheet's Stop button) ends
                // quietly with whatever arrived so far — it is not an
                // error, and the caller must not show a failure for it.
                if Task.isCancelled {
                    finish(nil)
                } else {
                    let message = error.localizedDescription
                    await MainActor.run { onDone(message) }
                }
            }
        }
    }

    private static func extractDelta(provider: AIProvider, json: [String: Any]) -> String? {
        switch provider {
        case .gemini:
            guard let candidates = json["candidates"] as? [[String: Any]],
                  let first = candidates.first,
                  let content = first["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]],
                  let firstPart = parts.first,
                  let text = firstPart["text"] as? String else { return nil }
            return text
        case .chatgpt, .custom, .balitech:
            guard let choices = json["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let delta = first["delta"] as? [String: Any],
                  let text = delta["content"] as? String else { return nil }
            return text
        case .claude:
            guard let delta = json["delta"] as? [String: Any],
                  delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String else { return nil }
            return text
        case .meta:
            return nil
        }
    }
}
