import Foundation
import WebKit
import Compression

/// WebExtension import, ported from the user's UltimateBrowser
/// (ExtensionStore + MiniZip + webext_shim + ExtensionResourceHandler).
/// Installs real Chrome/Firefox/Safari-format extensions: the manifest
/// is parsed, content scripts become BrowserExtension records (with a
/// chrome/browser shim), declarativeNetRequest static rules become
/// WKContentRuleList JSON, and extension files are served to pages
/// through the mjrext:// scheme. What UltimateBrowser itself documents
/// as unsupported stays unsupported here too: no background/service
/// worker, no popup UI, no chrome.tabs/windows, no dynamic webRequest.
/// DRM tooling (drm_extractor.js) and the FFmpegKit stitcher were
/// deliberately NOT ported.
enum WebExtensionImporter {

    // MARK: - Manifest

    struct RawManifest: Codable {
        let name: String?
        let version: String?
        let manifest_version: Int?
        let content_scripts: [RawContentScript]?
        let declarative_net_request: RawDNR?
    }

    struct RawContentScript: Codable {
        let matches: [String]?
        let js: [String]?
        let css: [String]?
        let run_at: String?
    }

    struct RawDNR: Codable {
        let rule_resources: [RawRuleResource]?
    }

    struct RawRuleResource: Codable {
        let id: String?
        let enabled: Bool?
        let path: String?
    }

    enum ImportError: LocalizedError {
        case noManifest
        case badManifest(String)
        case nothingUsable
        case unzipFailed

        var errorDescription: String? {
            switch self {
            case .noManifest: return "manifest.json tidak ditemukan di dalam arsip/folder."
            case .badManifest(let why): return "manifest.json tidak bisa dibaca: \(why)"
            case .nothingUsable: return "Ekstensi tidak punya content script atau aturan declarativeNetRequest yang bisa dipakai."
            case .unzipFailed: return "Arsip tidak bisa dibuka (bukan .zip/.crx yang valid)."
            }
        }
    }

    // MARK: - Install dir

    static var installDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MJRExtensions", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static func removeInstallDir(for extId: String) {
        try? FileManager.default.removeItem(at: installDir.appendingPathComponent(extId))
    }

    // MARK: - Entry points

    /// Imports a .crx or .zip file's bytes. The CRX header (if any) is
    /// stripped, the zip is unpacked with the dependency-free MiniZip,
    /// and the extension folder is moved into the install dir.
    static func importArchive(data: Data, source: String) throws -> [BrowserExtension] {
        let zip = stripToZip(data)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try WebExtZip.unzip(data: zip, to: tmp)
        } catch {
            throw ImportError.unzipFailed
        }
        guard let root = findManifestRoot(tmp) else { throw ImportError.noManifest }
        let id = UUID().uuidString
        let dest = installDir.appendingPathComponent(id)
        try relocate(root: root, into: dest)
        return try finalizeInstall(id: id, source: source)
    }

    /// Imports an unpacked extension folder (copied, so the original
    /// can go away afterwards).
    static func importFolder(_ folder: URL, source: String) throws -> [BrowserExtension] {
        guard let root = findManifestRoot(folder) else { throw ImportError.noManifest }
        let id = UUID().uuidString
        let dest = installDir.appendingPathComponent(id)
        try FileManager.default.copyItem(at: root, to: dest)
        return try finalizeInstall(id: id, source: source)
    }

    // MARK: - Finalize

    private static func finalizeInstall(id: String, source: String) throws -> [BrowserExtension] {
        let dest = installDir.appendingPathComponent(id)
        let manifestURL = dest.appendingPathComponent("manifest.json")
        let data: Data
        do {
            data = try Data(contentsOf: manifestURL)
        } catch {
            throw ImportError.badManifest(error.localizedDescription)
        }
        let manifest: RawManifest
        do {
            manifest = try JSONDecoder().decode(RawManifest.self, from: data)
        } catch {
            throw ImportError.badManifest(error.localizedDescription)
        }
        var name = manifest.name ?? "Ekstensi"
        if name.hasPrefix("__MSG_") {
            name = name.replacingOccurrences(of: "__MSG_", with: "").replacingOccurrences(of: "__", with: "")
        }
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { name = "Ekstensi" }

        // declarativeNetRequest static rules, converted to
        // WKContentRuleList JSON (subset: block/allow only).
        var dnrJSON: String?
        if let resources = manifest.declarative_net_request?.rule_resources {
            var wkRules: [[String: Any]] = []
            for res in resources where (res.enabled ?? true) {
                guard let path = res.path else { continue }
                let ruleURL = dest.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
                if let d = try? Data(contentsOf: ruleURL),
                   let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] {
                    wkRules.append(contentsOf: webkitRules(fromDNR: arr))
                }
            }
            if !wkRules.isEmpty,
               let jd = try? JSONSerialization.data(withJSONObject: wkRules),
               let js = String(data: jd, encoding: .utf8) {
                dnrJSON = js
            }
        }

        var records: [BrowserExtension] = []
        let scripts = manifest.content_scripts ?? []
        for (index, cs) in scripts.enumerated() {
            let matches = cs.matches ?? []
            var parts: [String] = []
            for css in cs.css ?? [] {
                if let cssText = readTextFile(dest, css) {
                    parts.append("(function(){var st=document.createElement('style');st.textContent=\(jsStringLiteral(cssText));(document.head||document.documentElement).appendChild(st);})();")
                }
            }
            for jsFile in cs.js ?? [] {
                if let jsText = readTextFile(dest, jsFile) {
                    // Local chrome/browser binding for this extension's
                    // install id; the shim factory itself is injected
                    // once per document by configureContent.
                    parts.append("(function(){var chrome=window.__mjrExtAPI(\(jsStringLiteral(id)));var browser=chrome;\n\(jsText)\n})();")
                }
            }
            guard !parts.isEmpty else { continue }
            let recordName = scripts.count > 1 ? "\(name) (\(index + 1))" : name
            records.append(BrowserExtension(
                name: recordName,
                source: parts.joined(separator: "\n"),
                enabled: true,
                atDocumentStart: (cs.run_at ?? "document_idle") == "document_start",
                matches: matches,
                imported: true,
                importedExtId: id,
                dnrRulesJSON: records.isEmpty ? dnrJSON : nil))
        }
        if records.isEmpty, let dnrJSON {
            // Rules-only extension (e.g. an adblock list pack): one
            // toggle record carrying the rules, no script body.
            records.append(BrowserExtension(
                name: "\(name) (aturan)",
                source: "",
                enabled: true,
                imported: true,
                importedExtId: id,
                dnrRulesJSON: dnrJSON))
        }
        guard !records.isEmpty else {
            try? FileManager.default.removeItem(at: dest)
            throw ImportError.nothingUsable
        }
        _ = source
        return records
    }

    private static func readTextFile(_ dir: URL, _ relative: String) -> String? {
        let url = dir.appendingPathComponent(relative.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        guard let data = try? Data(contentsOf: url) else { return nil }
        return BrowserExtension.decodeScript(data)
    }

    /// Encodes a string as a JS string literal via JSON encoding
    /// (JSON strings are valid JS strings for this content).
    static func jsStringLiteral(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [s]),
              var lit = String(data: data, encoding: .utf8) else { return "\"\"" }
        lit.removeFirst()
        lit.removeLast()
        return lit
    }

    // MARK: - CRX / zip helpers

    /// Strips a CRX header: a CRX file is a header followed by a zip.
    /// A plain zip already starts with the PK signature and passes
    /// through untouched.
    static func stripToZip(_ data: Data) -> Data {
        let sig: [UInt8] = [0x50, 0x4B, 0x03, 0x04]
        let bytes = [UInt8](data)
        if bytes.count >= 4, Array(bytes[0..<4]) == sig { return data }
        if let range = data.range(of: Data(sig)) { return data.subdata(in: range.lowerBound..<data.count) }
        return data
    }

    private static func findManifestRoot(_ dir: URL) -> URL? {
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("manifest.json").path) { return dir }
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return nil }
        for item in items where (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            if FileManager.default.fileExists(atPath: item.appendingPathComponent("manifest.json").path) { return item }
        }
        return nil
    }

    private static func relocate(root: URL, into dest: URL) throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: root, to: tmp)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
    }

    // MARK: - DNR conversion (subset/approx, as in UltimateBrowser)

    static func webkitRules(fromDNR rules: [[String: Any]]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for r in rules {
            guard let action = r["action"] as? [String: Any], let type = action["type"] as? String else { continue }
            let cond = r["condition"] as? [String: Any] ?? [:]
            var urlFilter = ".*"
            if let rf = cond["regexFilter"] as? String { urlFilter = rf }
            else if let uf = cond["urlFilter"] as? String { urlFilter = convertChromeUrlFilter(uf) }
            var wkAction: [String: Any]
            switch type {
            case "block": wkAction = ["type": "block"]
            case "allow", "allowAllRequests": wkAction = ["type": "ignore-previous-rules"]
            default: continue
            }
            out.append(["trigger": ["url-filter": urlFilter], "action": wkAction])
        }
        return out
    }

    static func convertChromeUrlFilter(_ f: String) -> String {
        var s = f
        s = s.replacingOccurrences(of: "||", with: "")
        s = s.replacingOccurrences(of: "^", with: "")
        let specials = "\\.[]{}()+?|$"
        var escaped = ""
        for ch in s {
            if specials.contains(ch) { escaped.append("\\"); escaped.append(ch) }
            else if ch == "*" { escaped.append(".*") }
            else { escaped.append(ch) }
        }
        return escaped.isEmpty ? ".*" : escaped
    }
}

/// Minimal unzip without external dependencies: store (0) and
/// deflate (8) only, no Zip64. Enough for WebExtension archives.
enum WebExtZip {
    enum ZipError: Error { case notZip, inflateFailed, badEntry, tooLarge }

    /// Batas keamanan ekstraksi (anti Zip Slip / zip bomb): satu arsip
    /// ekstensi tidak boleh mengembang melewati 50 MB total atau
    /// 20 MB per berkas. Entri yang lolos dari folder tujuan, symlink,
    /// atau absolut selalu dilewati — arsip berbahaya tidak boleh
    /// menimpa berkas aplikasi di luar folder ekstensi (audit v1.2.46).
    static let maxTotalExtractedBytes = 50_000_000
    static let maxSingleFileBytes = 20_000_000

    static func unzip(data: Data, to dest: URL) throws {
        let d = data.startIndex == 0 ? data : Data(data)
        let eocd = try findEOCD(d)
        let count = Int(readU16(d, eocd + 10))
        var p = Int(readU32(d, eocd + 16))
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let destPath = dest.standardized.path
        var totalWritten = 0

        /// Jalur aman di dalam `dest`, atau nil kalau entri lolos keluar
        /// (Zip Slip), absolut, atau symlink. Standardisasi dulu, baru
        /// periksa prefix — `appendingPathComponent` saja tidak cukup
        /// karena `../` tetap lolos.
        func safeURL(for name: String) -> URL? {
            guard !name.isEmpty, !name.hasPrefix("/") else { return nil }
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.contains("..") else { return nil }
            let url = dest.appendingPathComponent(name).standardized
            let path = url.path
            guard path == destPath || path.hasPrefix(destPath + "/") else { return nil }
            return url
        }

        for _ in 0..<count {
            guard p + 46 <= d.count, readU32(d, p) == 0x02014b50 else { break }
            let method = Int(readU16(d, p + 10))
            let compSize = Int(readU32(d, p + 20))
            let uncomp = Int(readU32(d, p + 24))
            let fnLen = Int(readU16(d, p + 28))
            let extraLen = Int(readU16(d, p + 30))
            let cmtLen = Int(readU16(d, p + 32))
            let localOff = Int(readU32(d, p + 42))
            let externalAttrs = readU32(d, p + 38)
            let name = String(data: d.subdata(in: (p + 46)..<(p + 46 + fnLen)), encoding: .utf8) ?? ""
            p += 46 + fnLen + extraLen + cmtLen

            // Symlink (mode Unix 0o120000 di 16 bit atas atribut
            // eksternal) tidak pernah diekstrak: symlink bisa menunjuk
            // keluar sandbox dan membuat tulis berikutnya lolos.
            let unixMode = Int(externalAttrs >> 16) & 0o170000
            guard unixMode != 0o120000 else { continue }
            guard let fileURL = safeURL(for: name) else { continue }

            if name.isEmpty || name.hasSuffix("/") {
                try? FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: true)
                continue
            }
            guard uncomp <= maxSingleFileBytes else { continue }
            guard localOff + 30 <= d.count, readU32(d, localOff) == 0x04034b50 else { continue }
            let lfn = Int(readU16(d, localOff + 26))
            let lext = Int(readU16(d, localOff + 28))
            let start = localOff + 30 + lfn + lext
            guard start + compSize <= d.count else { continue }
            let comp = d.subdata(in: start..<(start + compSize))

            let out: Data
            if method == 0 { out = comp }
            else if method == 8 { out = try inflate(comp, expected: uncomp) }
            else { continue }

            totalWritten += out.count
            guard totalWritten <= maxTotalExtractedBytes else { throw ZipError.tooLarge }

            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try out.write(to: fileURL)
        }
    }

    private static func findEOCD(_ d: Data) throws -> Int {
        let sig: UInt32 = 0x06054b50
        guard d.count >= 22 else { throw ZipError.notZip }
        let lower = max(0, d.count - (22 + 65536))
        var i = d.count - 22
        while i >= lower {
            if readU32(d, i) == sig { return i }
            i -= 1
        }
        throw ZipError.notZip
    }

    private static func inflate(_ input: Data, expected: Int) throws -> Data {
        if expected == 0 { return Data() }
        // Jangan alokasikan sesuai ukuran yang dideklarasikan zip tanpa
        // batas: deklarasi raksasa = alokasi raksasa (zip bomb).
        guard expected <= maxSingleFileBytes else { throw ZipError.tooLarge }
        var dst = Data(count: expected)
        let n = dst.withUnsafeMutableBytes { (dp: UnsafeMutableRawBufferPointer) -> Int in
            input.withUnsafeBytes { (sp: UnsafeRawBufferPointer) -> Int in
                guard let dbase = dp.bindMemory(to: UInt8.self).baseAddress,
                      let sbase = sp.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dbase, expected, sbase, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0 else { throw ZipError.inflateFailed }
        return dst.prefix(n)
    }

    private static func readU16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[o]) | (UInt16(d[o + 1]) << 8)
    }

    private static func readU32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
    }
}

/// The chrome/browser API subset for imported extensions, ported from
/// UltimateBrowser's webext_shim.js: storage.local/sync backed by
/// per-extension localStorage keys, runtime.sendMessage/onMessage
/// (in-page bus only), i18n.getMessage (echoes the key), and
/// runtime.getURL through the mjrext:// scheme. Installed once per
/// document, before any imported content script.
enum WebExtensionShim {
    static let script = """
    (function() {
      'use strict';
      if (window.__mjrExtAPI) return;
      function area(extId, ns) {
        var pfx = '__mjrext_' + extId + '_' + ns + '_';
        function K(k) { return pfx + k; }
        return {
          get: function(keys, cb) {
            var out = {};
            try {
              if (keys == null) {
                for (var i = 0; i < localStorage.length; i++) {
                  var kk = localStorage.key(i);
                  if (kk.indexOf(pfx) === 0) out[kk.slice(pfx.length)] = JSON.parse(localStorage.getItem(kk));
                }
              } else if (typeof keys === 'string') {
                var v = localStorage.getItem(K(keys)); if (v != null) out[keys] = JSON.parse(v);
              } else if (Array.isArray(keys)) {
                keys.forEach(function(x){ var v = localStorage.getItem(K(x)); if (v != null) out[x] = JSON.parse(v); });
              } else {
                Object.keys(keys).forEach(function(x){ var v = localStorage.getItem(K(x)); out[x] = v != null ? JSON.parse(v) : keys[x]; });
              }
            } catch (e) {}
            if (cb) cb(out);
            return Promise.resolve(out);
          },
          set: function(obj, cb) {
            try { Object.keys(obj).forEach(function(x){ localStorage.setItem(K(x), JSON.stringify(obj[x])); }); } catch (e) {}
            if (cb) cb(); return Promise.resolve();
          },
          remove: function(keys, cb) {
            try { (Array.isArray(keys) ? keys : [keys]).forEach(function(x){ localStorage.removeItem(K(x)); }); } catch (e) {}
            if (cb) cb(); return Promise.resolve();
          },
          clear: function(cb) {
            try { for (var i = localStorage.length - 1; i >= 0; i--) { var kk = localStorage.key(i); if (kk.indexOf(pfx) === 0) localStorage.removeItem(kk); } } catch (e) {}
            if (cb) cb(); return Promise.resolve();
          }
        };
      }
      var buses = {};
      window.__mjrExtAPI = function(extId) {
        if (!buses[extId]) buses[extId] = [];
        var listeners = buses[extId];
        function getURL(p) { p = String(p || ''); if (p.charAt(0) === '/') p = p.slice(1); return 'mjrext://' + extId + '/' + p; }
        var api = {
          runtime: {
            id: extId,
            getURL: getURL,
            sendMessage: function(msg, cb) {
              listeners.forEach(function(l){ try { l(msg, {}, function(){}); } catch (e) {} });
              if (cb) cb(); return Promise.resolve();
            },
            onMessage: {
              addListener: function(fn){ listeners.push(fn); },
              removeListener: function(fn){ buses[extId] = listeners.filter(function(x){ return x !== fn; }); }
            },
            lastError: null
          },
          storage: { local: area(extId, 'local'), sync: area(extId, 'sync') },
          i18n: { getMessage: function(k){ return k; } },
          extension: { getURL: getURL }
        };
        return api;
      };
    })();
    """
}

/// Serves an imported extension's files to pages through
/// mjrext://<extId>/<path> (chrome.runtime.getURL). Paths are
/// sanitised so ".." can never escape the extension's folder.
final class MJRExtensionResourceHandler: NSObject, WKURLSchemeHandler {
    static let shared = MJRExtensionResourceHandler()

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url, let extId = url.host else {
            urlSchemeTask.didFailWithError(NSError(domain: "mjrext", code: 400)); return
        }
        let path = url.path
        let clean = path.replacingOccurrences(of: "..", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fileURL = WebExtensionImporter.installDir.appendingPathComponent(extId).appendingPathComponent(clean)
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(NSError(domain: "mjrext", code: 404)); return
        }
        let resp = URLResponse(url: url, mimeType: Self.mime(for: fileURL.pathExtension.lowercased()), expectedContentLength: data.count, textEncodingName: nil)
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    static func mime(for ext: String) -> String {
        switch ext {
        case "js": return "application/javascript"
        case "json": return "application/json"
        case "css": return "text/css"
        case "html", "htm": return "text/html"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }
}
