import SwiftUI
import WebKit
import ZIPFoundation

/// "Unduh Source Web": saves the current page as a working offline copy —
/// the live DOM as index.html plus every script, stylesheet, image and font
/// the page uses, with all references rewritten to relative local paths,
/// packed into a folder and a ZIP in Downloads.
///
/// What it is for: studying how a page is built ("biar kalau mau
/// implementasikan sesuatu itu gampang"). What it is not: a whole-site
/// ripper (one page only, no crawling), a media downloader (video and audio
/// files are skipped — use "Cari video & media" for those), or a way around
/// access walls (a page that needs a login still needs one; assets the page
/// itself could not load are not in the download either).
///
/// Limits (so a bad page cannot run away): at most 200 files, 100 MB total,
/// 20 MB per file. Failed files are skipped and counted, never fatal.
final class WebSourceDownloader: ObservableObject {

    enum Phase: Equatable {
        case collecting
        case downloading(done: Int, total: Int)
        case done(folderName: String, zipName: String, files: Int, bytes: Int64, skipped: Int)
        case failed(String)

        static func == (lhs: Phase, rhs: Phase) -> Bool {
            switch (lhs, rhs) {
            case (.collecting, .collecting): return true
            case let (.downloading(a, b), .downloading(c, d)): return a == c && b == d
            case let (.done(a, b, c, d, e), .done(f, g, h, i, j)): return a == f && b == g && c == h && d == i && e == j
            case let (.failed(a), .failed(b)): return a == b
            default: return false
            }
        }
    }

    @Published private(set) var phase: Phase = .collecting
    @Published var beautifyJS = false
    let pageTitle: String
    let pageURL: URL

    static let maxFiles = 200
    static let maxTotalBytes: Int64 = 100 * 1024 * 1024
    static let maxFileBytes: Int64 = 20 * 1024 * 1024
    private static let mediaExts: Set<String> = ["mp4", "mov", "mkv", "webm", "m4v", "avi", "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus"]

    init(pageURL: URL, pageTitle: String = "") {
        self.pageURL = pageURL
        self.pageTitle = pageTitle
    }

    func fail(_ message: String) {
        Task { @MainActor in self.phase = .failed(message) }
    }

    // MARK: - Page scan (runs inside the web view)

    /// Collects the live DOM plus every asset the page references. No
    /// backslashes, no regex, no template literals: this string is a Swift
    /// literal, and Swift would read a backslash as an escape.
    static let collectScript = """
    (function() {
      var out = { title: document.title || '', html: '', assets: [] };
      var seen = {};
      function abs(u) { try { return new URL(u, document.baseURI).href; } catch (e) { return ''; } }
      function push(kind, raw, srcset) {
        if (!raw) return;
        var a = abs(raw);
        if (!a || a.indexOf('http') !== 0) return;
        if (seen[a]) return;
        seen[a] = true;
        out.assets.push({ kind: kind, raw: raw, abs: a, srcset: srcset ? 1 : 0 });
      }
      function pushSrcset(el) {
        var ss = el.getAttribute('srcset') || '';
        var parts = ss.split(',');
        for (var i = 0; i < parts.length; i++) {
          var tok = parts[i].trim().split(' ')[0];
          if (tok) push('image', tok, true);
        }
      }
      var scripts = document.querySelectorAll('script[src]');
      for (var i = 0; i < scripts.length; i++) push('script', scripts[i].getAttribute('src'));
      var links = document.querySelectorAll('link[rel="stylesheet"]');
      for (var j = 0; j < links.length; j++) push('css', links[j].getAttribute('href'));
      var imgs = document.querySelectorAll('img');
      for (var k = 0; k < imgs.length; k++) { push('image', imgs[k].getAttribute('src')); pushSrcset(imgs[k]); }
      var posters = document.querySelectorAll('video[poster]');
      for (var m = 0; m < posters.length; m++) push('image', posters[m].getAttribute('poster'));
      var preloads = document.querySelectorAll('link[rel="preload"]');
      for (var n = 0; n < preloads.length; n++) {
        var as = preloads[n].getAttribute('as') || '';
        if (as === 'style') push('css', preloads[n].getAttribute('href'));
        else if (as === 'script') push('script', preloads[n].getAttribute('href'));
        else if (as === 'font') push('font', preloads[n].getAttribute('href'));
        else if (as === 'image') push('image', preloads[n].getAttribute('href'));
      }
      out.html = document.documentElement.outerHTML;
      return JSON.stringify(out);
    })()
    """

    struct SourceAsset {
        enum Kind: String { case script, css, image, font, other }
        let raw: String
        let url: URL
        let kind: Kind
        let isSrcset: Bool
    }

    struct SourceCollection {
        let pageURL: URL?
        let title: String
        let html: String
        let assets: [SourceAsset]
    }

    static func parse(_ result: Any?, baseURL: URL?) -> SourceCollection? {
        guard let json = result as? String, let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let html = obj["html"] as? String,
              let arr = obj["assets"] as? [[String: Any]] else { return nil }
        let title = obj["title"] as? String ?? ""
        let assets: [SourceAsset] = arr.compactMap { d in
            guard let raw = d["raw"] as? String, let abs = d["abs"] as? String, let kind = d["kind"] as? String,
                  let url = URL(string: abs),
                  url.scheme == "http" || url.scheme == "https" else { return nil }
            let isSrcset = (d["srcset"] as? NSNumber)?.boolValue ?? false
            return SourceAsset(raw: raw, url: url, kind: SourceAsset.Kind(rawValue: kind) ?? .other, isSrcset: isSrcset)
        }
        return SourceCollection(pageURL: baseURL, title: title, html: html, assets: assets)
    }

    // MARK: - Download

    func start(from collection: SourceCollection, cookies: [HTTPCookie]) {
        Task.detached { [weak self] in
            await self?.run(collection: collection, cookies: cookies)
        }
    }

    private func setPhase(_ p: Phase) async {
        await MainActor.run { self.phase = p }
    }

    private func run(collection: SourceCollection, cookies: [HTTPCookie]) async {
        let fm = FileManager.default
        let folderName = Self.folderName(host: pageURL.host ?? "web", title: collection.title)
        let folder = DownloadStore.downloadsDirectory().appendingPathComponent(folderName, isDirectory: true)
        do { try fm.createDirectory(at: folder, withIntermediateDirectories: true) } catch {
            await setPhase(.failed("Tidak bisa membuat folder di Downloads."))
            return
        }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: config)

        // 1. Classify + assign local paths (video/audio skipped by design).
        var items: [DownloadItem] = []
        var usedPaths = Set<String>()
        var skipped = 0
        for asset in collection.assets {
            let ext = asset.url.pathExtension.lowercased()
            if Self.mediaExts.contains(ext) { skipped += 1; continue }
            guard items.count < Self.maxFiles else { skipped += 1; continue }
            let kind = Self.refinedKind(asset: asset, ext: ext)
            let dir: String
            switch kind {
            case .script: dir = "js"
            case .css: dir = "css"
            case .image: dir = "img"
            case .font: dir = "fonts"
            case .other: dir = "assets"
            }
            let fileName = Self.uniqueFileName(from: asset.url, kind: kind, usedPaths: &usedPaths, dir: dir)
            let local = dir + "/" + fileName
            items.append(DownloadItem(raw: asset.raw, url: asset.url, kind: kind, local: local, isSrcset: asset.isSrcset))
        }
        if items.isEmpty {
            await setPhase(.failed("Halaman ini tidak punya file source yang bisa diunduh (script / css / gambar / font)."))
            return
        }

        // 2. Download the listed assets, 4 at a time.
        var totalBytes: Int64 = 0
        var downloaded: [DownloadItem: Data] = [:]
        var total = items.count
        await setPhase(.downloading(done: 0, total: total))
        var done = 0
        for chunk in items.chunked(into: 4) {
            await withTaskGroup(of: (DownloadItem, Data?).self) { group in
                for item in chunk {
                    group.addTask {
                        let data = await Self.fetch(url: item.url, cookies: cookies, session: session)
                        return (item, data)
                    }
                }
                for await (item, data) in group {
                    done += 1
                    if let data, Int64(data.count) <= Self.maxFileBytes, totalBytes + Int64(data.count) <= Self.maxTotalBytes {
                        downloaded[item] = data
                        totalBytes += Int64(data.count)
                    } else {
                        skipped += 1
                    }
                    await setPhase(.downloading(done: done, total: total))
                }
            }
        }

        // 3. Process CSS files: their url(...) and @import refs are assets too.
        var localByAbsolute: [String: String] = [:]
        for item in items where downloaded[item] != nil { localByAbsolute[item.url.absoluteString] = item.local }
        var cssExtra: [DownloadItem] = []
        for item in items where item.kind == .css {
            guard let data = downloaded[item], let text = String(data: data, encoding: .utf8) else { continue }
            let refs = Self.cssReferences(in: text)
            for ref in refs {
                guard let refURL = URL(string: ref, relativeTo: item.url)?.absoluteURL,
                      refURL.scheme == "http" || refURL.scheme == "https",
                      localByAbsolute[refURL.absoluteString] == nil,
                      items.count + cssExtra.count < Self.maxFiles else { continue }
                let ext = refURL.pathExtension.lowercased()
                if Self.mediaExts.contains(ext) { continue }
                let kind: SourceAsset.Kind = Self.kind(forExtension: ext)
                let dir = kind == .image ? "img" : kind == .font ? "fonts" : kind == .css ? "css" : "assets"
                let fileName = Self.uniqueFileName(from: refURL, kind: kind, usedPaths: &usedPaths, dir: dir)
                let extra = DownloadItem(raw: ref, url: refURL, kind: kind, local: dir + "/" + fileName, isSrcset: false)
                cssExtra.append(extra)
                localByAbsolute[refURL.absoluteString] = extra.local
            }
        }
        if !cssExtra.isEmpty {
            total += cssExtra.count
            await setPhase(.downloading(done: done, total: total))
            for chunk in cssExtra.chunked(into: 4) {
                await withTaskGroup(of: (DownloadItem, Data?).self) { group in
                    for item in chunk {
                        group.addTask {
                            let data = await Self.fetch(url: item.url, cookies: cookies, session: session)
                            return (item, data)
                        }
                    }
                    for await (item, data) in group {
                        done += 1
                        if let data, Int64(data.count) <= Self.maxFileBytes, totalBytes + Int64(data.count) <= Self.maxTotalBytes {
                            downloaded[item] = data
                            totalBytes += Int64(data.count)
                        } else {
                            skipped += 1
                        }
                        await setPhase(.downloading(done: done, total: total))
                    }
                }
            }
        }

        // 4. Rewrite CSS files (their own url(...) / @import refs -> local).
        for item in items + cssExtra where item.kind == .css {
            guard let data = downloaded[item], var text = String(data: data, encoding: .utf8) else { continue }
            text = Self.rewriteCSSReferences(in: text, baseURL: item.url, localByAbsolute: localByAbsolute)
            downloaded[item] = Data(text.utf8)
        }

        // 5. Rewrite the HTML: quoted attribute values first (longest raw
        // first, so a shared prefix cannot corrupt a longer name), then
        // srcset tokens (rewritten token by token, inside the attribute
        // only — a plain substring replace would also hit <script> code),
        // then url(...) inside <style> blocks and style="..." attributes,
        // then drop <base> (it would point the saved copy's relative paths
        // back at the live site).
        var html = collection.html
        let rawMap: [(String, String)] = (items + cssExtra).compactMap { item in
            guard downloaded[item] != nil else { return nil }
            return (item.raw, item.local)
        }.sorted { $0.0.count > $1.0.count }
        for (raw, local) in rawMap {
            html = html.replacingOccurrences(of: "\"" + raw + "\"", with: "\"" + local + "\"")
            html = html.replacingOccurrences(of: "'" + raw + "'", with: "'" + local + "'")
        }
        html = Self.rewriteSrcsets(in: html, rawMap: rawMap)
        html = Self.rewriteInlineStyleURLs(in: html, pageURL: pageURL, localByAbsolute: localByAbsolute)
        html = html.replacing(#/<base[^>]*>/#, with: "")
        let header = "<!-- Saved by Mister Download Manager from \(pageURL.absoluteString) — offline copy, assets rewritten to local paths. -->\n"
        html = header + html

        // 6. Write everything + ZIP.
        let beautify = await MainActor.run { self.beautifyJS }
        do {
            let indexURL = folder.appendingPathComponent("index.html")
            try Data(html.utf8).write(to: indexURL)
            var written = 1
            for item in items + cssExtra {
                guard var data = downloaded[item] else { continue }
                if beautify, item.kind == .script, let text = String(data: data, encoding: .utf8) {
                    data = Data(JSBeautifier.beautify(text).utf8)
                }
                let dest = folder.appendingPathComponent(item.local)
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: dest)
                written += 1
            }
            let zipName = folderName + ".zip"
            let zipURL = DownloadStore.downloadsDirectory().appendingPathComponent(zipName)
            try? fm.removeItem(at: zipURL)
            let archive = try Archive(url: zipURL, accessMode: .create)
            let files = try fm.subpathsOfDirectory(atPath: folder.path)
            for rel in files.sorted() {
                let fileURL = folder.appendingPathComponent(rel)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else { continue }
                try archive.addEntry(with: rel, fileURL: fileURL, compressionMethod: .deflate)
            }
            await setPhase(.done(folderName: folderName, zipName: zipName, files: written, bytes: totalBytes + Int64(html.utf8.count), skipped: skipped))
        } catch {
            await setPhase(.failed("Gagal menyimpan file: \(error.localizedDescription)"))
        }
    }

    // MARK: - Helpers

    private struct DownloadItem: Hashable {
        let raw: String
        let url: URL
        let kind: SourceAsset.Kind
        let local: String
        let isSrcset: Bool
    }

    private static func refinedKind(asset: SourceAsset, ext: String) -> SourceAsset.Kind {
        if asset.kind != .other { return asset.kind }
        return kind(forExtension: ext)
    }

    private static func kind(forExtension ext: String) -> SourceAsset.Kind {
        switch ext {
        case "js", "mjs": return .script
        case "css": return .css
        case "png", "jpg", "jpeg", "gif", "webp", "svg", "ico", "avif", "bmp": return .image
        case "woff", "woff2", "ttf", "otf", "eot": return .font
        default: return .other
        }
    }

    private static func uniqueFileName(from url: URL, kind: SourceAsset.Kind, usedPaths: inout Set<String>, dir: String) -> String {
        var name = url.lastPathComponent
        if name.isEmpty || !name.contains(".") {
            let fallback: String
            switch kind {
            case .script: fallback = "script.js"
            case .css: fallback = "style.css"
            case .image: fallback = "image.png"
            case .font: fallback = "font.woff2"
            case .other: fallback = "file"
            }
            name = fallback
        }
        name = name.components(separatedBy: CharacterSet(charactersIn: "/\\?#%*:|\"<>")).joined()
        if name.isEmpty { name = "file" }
        var candidate = name
        var n = 2
        while usedPaths.contains(dir + "/" + candidate) {
            let base = (candidate as NSString).deletingPathExtension
            let ext = (candidate as NSString).pathExtension
            candidate = ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)"
            n += 1
        }
        usedPaths.insert(dir + "/" + candidate)
        return candidate
    }

    private static func folderName(host: String, title: String) -> String {
        let slug = title.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "-")
        let short = String(slug.prefix(40))
        let stamp = DateFormatter.sourceStamp.string(from: Date())
        let hostPart = host.replacingOccurrences(of: ".", with: "-")
        return "Source-" + hostPart + (short.isEmpty ? "" : "-" + short) + "-" + stamp
    }

    private static func fetch(url: URL, cookies: [HTTPCookie], session: URLSession) async -> Data? {
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        let matching = cookies.filter { cookie in
            let host = url.host ?? ""
            let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
            return host == domain || host.hasSuffix("." + domain)
        }
        if !matching.isEmpty {
            request.setValue(matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
            return data
        } catch {
            return nil
        }
    }

    /// url(...) and @import "..." references inside a CSS text.
    private static func cssReferences(in css: String) -> [String] {
        var out: [String] = []
        let urlRegex = #/url\(\s*['"]?([^'")]+)['"]?\s*\)/#
        for m in css.matches(of: urlRegex) {
            let ref = String(m.1).trimmingCharacters(in: .whitespaces)
            if !ref.isEmpty, !ref.hasPrefix("data:"), !ref.hasPrefix("#") { out.append(ref) }
        }
        let importRegex = #/@import\s+['"]([^'"]+)['"]/#
        for m in css.matches(of: importRegex) {
            let ref = String(m.1)
            if !ref.isEmpty { out.append(ref) }
        }
        return out
    }

    private static func rewriteCSSReferences(in css: String, baseURL: URL, localByAbsolute: [String: String]) -> String {
        var text = css
        let urlRegex = #/url\(\s*['"]?([^'")]+)['"]?\s*\)/#
        for m in text.matches(of: urlRegex).reversed() {
            let ref = String(m.1)
            guard let abs = URL(string: ref, relativeTo: baseURL)?.absoluteURL.absoluteString,
                  let local = localByAbsolute[abs] else { continue }
            text.replaceSubrange(m.range, with: "url(\"" + local + "\")")
        }
        let importRegex = #/@import\s+['"]([^'"]+)['"]/#
        for m in text.matches(of: importRegex).reversed() {
            let ref = String(m.1)
            guard let abs = URL(string: ref, relativeTo: baseURL)?.absoluteURL.absoluteString,
                  let local = localByAbsolute[abs] else { continue }
            text.replaceSubrange(m.range, with: "@import \"" + local + "\"")
        }
        return text
    }

    /// Rewrites srcset="..." tokens (URL token first, descriptor after),
    /// confined to the attribute value so <script> code is untouched.
    private static func rewriteSrcsets(in html: String, rawMap: [(String, String)]) -> String {
        var text = html
        var map: [String: String] = [:]
        for (raw, local) in rawMap where map[raw] == nil { map[raw] = local }
        func rewriteValue(_ value: String) -> String? {
            let parts = value.split(separator: ",", omittingEmptySubsequences: false)
            var changed = false
            let rewritten = parts.map { part -> String in
                var tokens = part.split(separator: " ", omittingEmptySubsequences: true)
                guard let first = tokens.first, let local = map[String(first)] else { return String(part) }
                tokens[0] = Substring(local)
                changed = true
                return tokens.joined(separator: " ")
            }.joined(separator: ",")
            return changed ? rewritten : nil
        }
        text = text.replacing(#/srcset="([^"]*)"/#) { m in
            guard let rewritten = rewriteValue(String(m.1)) else { return String(m.0) }
            return "srcset=\"" + rewritten + "\""
        }
        text = text.replacing(#/srcset='([^']*)'/#) { m in
            guard let rewritten = rewriteValue(String(m.1)) else { return String(m.0) }
            return "srcset='" + rewritten + "'"
        }
        return text
    }

    /// Rewrites url(...) only inside <style> blocks and style="..."
    /// attributes, so url(...) strings inside <script> code are untouched.
    private static func rewriteInlineStyleURLs(in html: String, pageURL: URL, localByAbsolute: [String: String]) -> String {
        var text = html
        text = text.replacing(#/(?s)(<style[^>]*>)(.*?)(</style>)/#) { m in
            let inner = String(m.2)
            let rewritten = rewriteCSSReferences(in: inner, baseURL: pageURL, localByAbsolute: localByAbsolute)
            guard rewritten != inner else { return String(m.0) }
            return String(m.1) + rewritten + String(m.3)
        }
        text = text.replacing(#/style="([^"]*)"/#) { m in
            let inner = String(m.1)
            let rewritten = rewriteCSSReferences(in: inner, baseURL: pageURL, localByAbsolute: localByAbsolute)
            guard rewritten != inner else { return String(m.0) }
            return "style=\"" + rewritten + "\""
        }
        return text
    }
}

private extension DateFormatter {
    static let sourceStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        return f
    }()
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        var out: [[Element]] = []
        var i = 0
        while i < count {
            out.append(Array(self[i..<Swift.min(i + size, count)]))
            i += size
        }
        return out
    }
}

/// Progress / result sheet for a source download.
struct SourceDownloadSheet: View {
    @ObservedObject var downloader: WebSourceDownloader
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                switch downloader.phase {
                case .collecting:
                    Label("Mengumpulkan daftar file…", systemImage: "list.bullet")
                    ProgressView()
                    Toggle("Rapikan file JS saat menyimpan", isOn: $downloader.beautifyJS)
                case let .downloading(done, total):
                    Label("Mengunduh source…", systemImage: "arrow.down.doc")
                    ProgressView(value: Double(done), total: Double(max(total, 1)))
                    Text("\(done) dari \(total) file")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Toggle("Rapikan file JS saat menyimpan", isOn: $downloader.beautifyJS)
                case let .done(folderName, zipName, files, bytes, skipped):
                    Label("Source tersimpan", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("\(files) file • \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
                        .font(.subheadline)
                    Text("Folder: \(folderName)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if skipped > 0 {
                        Text("\(skipped) file dilewati (video/audio, terlalu besar, atau gagal diunduh).")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ShareLink(item: DownloadStore.downloadsDirectory().appendingPathComponent(zipName)) {
                        Label("Bagikan ZIP (\(zipName))", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                    Text("Foldernya ada di Downloads — buka tab Files untuk melihat index.html dan semua file-nya.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                case let .failed(message):
                    Label("Gagal", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.subheadline)
                }
                Spacer()
            }
            .padding()
            .navigationTitle("Unduh Source Web")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Selesai") { dismiss() }
                }
            }
        }
    }
}
