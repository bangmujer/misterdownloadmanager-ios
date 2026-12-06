import CefSwiftUI
import Foundation

// Terjemah halaman di app Mac native (CEF): baca teks halaman lewat JS,
// terjemahkan via endpoint web Google Translate (tanpa API key — endpoint
// publik tidak resmi, bisa diganti nanti), tulis balik lewat JS. Bahasa
// sumber dideteksi otomatis (sl=auto). Teks asli disimpan di sisi JS
// (window.__mjrOriginals) sehingga "Tampilkan asli" tidak perlu muat ulang.
// Static namespace (tanpa ObservableObject) supaya tidak ada risiko
// isolasi Swift 6: state UI dipegang View dengan @State.
enum NativeTranslator {
    struct Language: Hashable {
        let code: String
        let name: String
    }

    static let languages: [Language] = [
        Language(code: "id", name: "Indonesia"),
        Language(code: "en", name: "Inggris"),
        Language(code: "zh-CN", name: "Mandarin"),
        Language(code: "ja", name: "Jepang"),
        Language(code: "ko", name: "Korea"),
        Language(code: "ar", name: "Arab"),
        Language(code: "de", name: "Jerman"),
        Language(code: "fr", name: "Prancis"),
        Language(code: "es", name: "Spanyol"),
        Language(code: "pt", name: "Portugis"),
        Language(code: "nl", name: "Belanda"),
        Language(code: "ru", name: "Rusia"),
        Language(code: "hi", name: "Hindi"),
        Language(code: "th", name: "Thailand"),
        Language(code: "vi", name: "Vietnam"),
        Language(code: "ms", name: "Melayu"),
        Language(code: "tl", name: "Filipina"),
        Language(code: "it", name: "Italia"),
        Language(code: "tr", name: "Turki"),
        Language(code: "uk", name: "Ukraina"),
    ]

    static var targetLanguage: String {
        get { UserDefaults.standard.string(forKey: "mjr.native.translate.target") ?? "id" }
        set { UserDefaults.standard.set(newValue, forKey: "mjr.native.translate.target") }
    }

    // JS: kumpulkan teks halaman (node teks yang terlihat, bukan script/style).
    // Tanpa backslash di dalam literal Swift — lolos scan_swift.py.
    private static let collectScript = """
        (() => {
          window.__mjrNodes = [];
          window.__mjrOriginals = [];
          function walk(node) {
            for (var c = node.firstChild; c; c = c.nextSibling) {
              if (c.nodeType === 3) {
                var t = c.nodeValue;
                if (t && t.trim().length > 1) { window.__mjrNodes.push(c); window.__mjrOriginals.push(t); }
              } else if (c.nodeType === 1) {
                var tag = c.tagName;
                if (tag !== 'SCRIPT' && tag !== 'STYLE' && tag !== 'NOSCRIPT' && tag !== 'TEXTAREA' && tag !== 'SELECT' && tag !== 'INPUT' && tag !== 'IFRAME') { walk(c); }
              }
            }
          }
          if (!document.body) return [];
          walk(document.body);
          return window.__mjrOriginals;
        })()
        """

    private static let restoreScript = """
        (() => {
          if (!window.__mjrNodes) return false;
          var n = 0;
          for (var i = 0; i < window.__mjrOriginals.length && i < window.__mjrNodes.length; i++) {
            var node = window.__mjrNodes[i];
            if (node.isConnected) { node.nodeValue = window.__mjrOriginals[i]; n++; }
          }
          return n > 0;
        })()
        """

    private static func applyScript(translated: [String]) -> String {
        // JSON-encode dulu supaya kutip/baris baru di teks aman di dalam JS.
        let data = (try? JSONSerialization.data(withJSONObject: translated)) ?? Data("[]".utf8)
        let json = String(decoding: data, as: UTF8.self)
        return """
            (() => {
              var t = \(json);
              var n = 0;
              for (var i = 0; i < t.length && i < window.__mjrNodes.length; i++) {
                var node = window.__mjrNodes[i];
                if (node.isConnected) { node.nodeValue = t[i]; n++; }
              }
              return n;
            })()
            """
    }

    enum TranslateError: Error, LocalizedError {
        case noText
        case badResponse
        case pageChanged

        var errorDescription: String? {
            switch self {
            case .noText: return "Tidak ada teks yang bisa diterjemahkan di halaman ini."
            case .badResponse: return "Layanan terjemah mengembalikan jawaban yang tidak dikenal."
            case .pageChanged: return "Halaman berubah saat menerjemahkan, coba lagi."
            }
        }
    }

    // Terjemahkan halaman yang sedang dibuka ke bahasa target.
    // Mengembalikan true kalau ada teks yang berhasil diganti.
    static func translate(page: CefPage, to target: String) async throws {
        let originals: [String] = try await page.evaluateJavaScript(collectScript, as: [String].self)
        guard !originals.isEmpty else { throw TranslateError.noText }
        let capped = Array(originals.prefix(400))
        var translated: [String] = []
        for chunk in capped.chunked(into: 20) {
            translated.append(contentsOf: try await translateTexts(chunk, to: target))
        }
        // Jangan pernah mengosongkan node: hasil kosong diganti teks aslinya.
        let safe = zip(translated, capped).map { $0.isEmpty ? $1 : $0 }
        let applied: Int = try await page.evaluateJavaScript(applyScript(translated: safe), as: Int.self)
        guard applied > 0 else { throw TranslateError.pageChanged }
    }

    static func restore(page: CefPage) async throws {
        let ok: Bool = try await page.evaluateJavaScript(restoreScript, as: Bool.self)
        guard ok else { throw TranslateError.pageChanged }
    }

    // Terjemahkan sekumpulan teks lewat endpoint web Google Translate (tanpa key).
    private static func translateTexts(_ texts: [String], to target: String) async throws -> [String] {
        var comps = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        comps.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: target),
            URLQueryItem(name: "dt", value: "t"),
        ] + texts.map { URLQueryItem(name: "q", value: $0) }
        guard let url = comps.url else { throw TranslateError.badResponse }
        let (data, _) = try await URLSession.shared.data(from: url)
        return try parseResponse(data, expected: texts.count)
    }

    // Respons endpoint: elemen pertama berisi satu entri per teks yang dikirim,
    // tiap entri berupa pasangan ["terjemahan", "asli", ...] atau grup pasangan
    // (kalau satu teks pecah jadi beberapa kalimat). Kedua bentuk ditangani.
    private static func parseResponse(_ data: Data, expected: Int) throws -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let first = json.first as? [Any], !first.isEmpty
        else { throw TranslateError.badResponse }
        var out: [String] = []
        for element in first {
            if let pair = element as? [Any], let text = pair.first as? String {
                out.append(text)
            } else if let group = element as? [[Any]] {
                let pieces = group.compactMap { ($0 as? [Any])?.first as? String }
                out.append(pieces.joined())
            }
        }
        guard out.count == expected else { throw TranslateError.badResponse }
        return out
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
