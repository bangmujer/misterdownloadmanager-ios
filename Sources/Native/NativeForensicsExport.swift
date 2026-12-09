import Foundation

// Laporan HTML forensik: salinan verbatim exportForensicsHTML dari
// Sources/Browser/NativeForensics.swift — hanya sumber direktori unduhan
// yang diganti (Downloads macOS) dan event/startTime jadi parameter
// (di iOS diambil dari session).
enum NativeForensicsExport {
    static func exportHTML(host: String, events: [ForensicEvent], startTime: Date?, storageDiff: [String] = []) -> URL? {
        let events = events
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        let stamp = f.string(from: Date())
        let tf = DateFormatter()
        tf.dateFormat = "HH:mm:ss"
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        func badge(_ kind: ForensicEventKind, _ label: String) -> String {
            let color: String
            switch kind {
            case .request: color = "#2563eb"
            case .hmac: color = "#d97706"
            case .key: color = "#16a34a"
            case .hash: color = "#6b7280"
            case .ws: color = "#0d9488"
            case .dom: color = "#4f46e5"
            case .track: color = "#dc2626"
            case .sse: color = "#0891b2"
            case .eval: color = "#7c3aed"
            case .wasm: color = "#4b5563"
            case .intercept: color = "#ea580c"
            case .webrtc: color = "#0ea5e9"
            case .sw: color = "#a16207"
            case .idb: color = "#db2777"
            case .perf: color = "#ca8a04"
            case .drm: color = "#9333ea"
            case .permission: color = "#059669"
            case .console: color = "#dc2626"
            case .storage: color = "#7c3aed"
            }
            return "<span style=\"display:inline-block;background:" + color + ";color:#fff;border-radius:10px;padding:2px 8px;font-size:11px;font-weight:600\">" + esc(label) + "</span>"
        }
        var html = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Laporan Forensik — " + esc(host) + "</title>"
        html += "<style>body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;margin:24px;max-width:960px;color:#1f2937;line-height:1.5}h1{font-size:22px;margin-bottom:4px}h2{font-size:17px;margin:28px 0 8px;border-bottom:2px solid #e5e7eb;padding-bottom:4px}.sub{color:#6b7280;font-size:13px}.cards{display:flex;flex-wrap:wrap;gap:10px;margin:16px 0}.card{border:1px solid #e5e7eb;border-radius:10px;padding:10px 14px;min-width:110px}.card b{font-size:20px;display:block}.card span{font-size:12px;color:#6b7280}table{border-collapse:collapse;width:100%;font-size:13px}th,td{border:1px solid #e5e7eb;padding:6px 8px;text-align:left;vertical-align:top}th{background:#f9fafb}code{font-size:12px;word-break:break-all;background:#f3f4f6;border-radius:4px;padding:1px 4px}details{margin-top:6px}summary{cursor:pointer;color:#2563eb;font-size:12px}.finding{border-left:3px solid #d97706;background:#fffbeb;border-radius:0 8px 8px 0;padding:8px 12px;margin:8px 0;font-size:13px}.finding.tok{border-color:#dc2626;background:#fef2f2}.finding.ok{border-color:#16a34a;background:#f0fdf4}ul{font-size:13px}</style></head><body>"
        html += "<h1>Laporan Forensik — " + esc(host) + "</h1><p class=\"sub\">Direkam " + stamp + " · MJR Browser · buka file ini di browser apa pun, tanpa internet.</p>"
        let tokenFindings = events.flatMap { $0.tokens }
        let hmacEvents = events.filter { $0.kind == .hmac }
        let keyEvents = events.filter { $0.kind == .key }
        let m3u8Events = events.filter { $0.m3u8 != nil }
        let trackEvents = events.filter { $0.kind == .track }
        let drmEvents = events.filter { $0.kind == .drm }
        let reqCount = events.filter { $0.kind == .request }.count
        let setCookies = events.flatMap { e in e.resHeaders.filter { $0.key.lowercased() == "set-cookie" }.map { $0.value } }
        html += "<div class=\"cards\">"
        html += "<div class=\"card\"><b>" + String(events.count) + "</b><span>total event</span></div>"
        html += "<div class=\"card\"><b>" + String(reqCount) + "</b><span>request</span></div>"
        html += "<div class=\"card\"><b>" + String(tokenFindings.count) + "</b><span>token ditemukan</span></div>"
        html += "<div class=\"card\"><b>" + String(hmacEvents.count) + "</b><span>HMAC</span></div>"
        html += "<div class=\"card\"><b>" + String(m3u8Events.count) + "</b><span>playlist m3u8</span></div>"
        html += "<div class=\"card\"><b>" + String(trackEvents.count) + "</b><span>API pelacak</span></div>"
        html += "<div class=\"card\"><b>" + String(drmEvents.count) + "</b><span>event DRM</span></div>"
        html += "</div>"
        // --- Temuan penting dulu: jawaban atas pertanyaan "token dibuat gimana, siapa yang manggil, HMAC dari mana" ---
        html += "<h2>Temuan penting</h2>"
        if tokenFindings.isEmpty && hmacEvents.isEmpty && m3u8Events.isEmpty && trackEvents.isEmpty && drmEvents.isEmpty {
            html += "<p class=\"sub\">Tidak ada token, HMAC, playlist, atau API pelacak yang tertangkap di rekaman ini.</p>"
        }
        for t in tokenFindings {
            html += "<div class=\"finding tok\"><b>" + esc(t.kind) + "</b> · " + esc(t.location) + " · <code>" + esc(t.name) + "</code><br>Nilai: <code>" + esc(String(t.value.prefix(120))) + "</code>"
            if !t.detail.isEmpty { html += "<br>" + esc(t.detail) }
            if let linked = t.linkedHMAC, !linked.isEmpty { html += "<br>Dibuat oleh HMAC: <code>" + esc(linked) + "</code>" }
            let recipe = NativeForensics.buildRecipe(token: t, hostEvents: events)
            html += "<br><b>Cara dibuat:</b><ol>"
            for s in recipe.steps { html += "<li>" + esc(s) + "</li>" }
            html += "</ol>"
            html += "</div>"
        }
        for h in hmacEvents {
            let maker = h.stack.split(separator: "\n").first.map(String.init) ?? ""
            html += "<div class=\"finding\"><b>HMAC " + esc(h.algo) + " " + esc(h.hash) + "</b><br>Pesan yang ditandatangani: <code>" + esc(String(h.message.prefix(200))) + "</code>"
            if !h.keyInfo.isEmpty { html += "<br>Kunci: <code>" + esc(String(h.keyInfo.prefix(120))) + "</code>" }
            if !h.hex.isEmpty { html += "<br>Hasil (hex): <code>" + esc(String(h.hex.prefix(80))) + "</code>" }
            if !maker.isEmpty { html += "<br>Dibuat oleh: <code>" + esc(maker) + "</code>" }
            html += "</div>"
        }
        for k in keyEvents {
            html += "<div class=\"finding ok\"><b>Kunci diimpor</b> · " + esc(k.algo) + "<br><code>" + esc(String(k.keyInfo.prefix(200))) + "</code></div>"
        }
        for m in m3u8Events {
            let info = m.m3u8!
            html += "<div class=\"finding ok\"><b>Playlist m3u8</b> · " + esc(m.url) + "<br>" + (info.isMaster ? "Master playlist · \(info.variants) varian kualitas" : "Media playlist · \(info.segments) segmen")
            if !info.tokenParams.isEmpty { html += "<br>Token di URL: <code>" + esc(info.tokenParams.joined(separator: ", ")) + "</code>" }
            html += "</div>"
        }
        for t in trackEvents {
            let maker = t.stack.split(separator: "\n").first.map(String.init) ?? ""
            html += "<div class=\"finding tok\"><b>API pelacak: " + esc(t.message) + "</b>"
            if !maker.isEmpty { html += "<br>Dipanggil oleh: <code>" + esc(maker) + "</code>" }
            html += "</div>"
        }
        if !drmEvents.isEmpty {
            let systems = Array(Set(drmEvents.map { $0.keyInfo.isEmpty ? "DRM" : $0.keyInfo })).sorted()
            html += "<div class=\"finding ok\"><b>DRM dipakai: " + esc(systems.joined(separator: ", ")) + "</b><br>\(drmEvents.count) event — sistem DRM, konfigurasi, permintaan lisensi, dan status kunci tercatat di timeline di bawah."
            let kids = Array(Set(drmEvents.flatMap { $0.drmKids })).sorted()
            if !kids.isEmpty { html += "<br>KID: <code>" + esc(kids.joined(separator: ", ")) + "</code>" }
            for ck in drmEvents.filter({ $0.algo == "clearkey-key" }) { html += "<br><b>Kunci ClearKey:</b> <code>" + esc(String(ck.message.prefix(200))) + "</code>" }
            for d in NativeForensics.diagnoseDRM(hostEvents: events) { html += "<br><b>Diagnosis (" + d.level + "):</b> " + esc(d.text) }
            html += "<br>Batas jujur: kunci konten tidak pernah terlihat — kunci itu hidup di dalam CDM (modul DRM browser) dan respons lisensi hanya diteruskan ke CDM. Yang tercatat: sistemnya (Widevine/FairPlay/PlayReady), initData/pssh (berisi KID), URL server lisensi (lewat request fetch/XHR setelah event lisensi), dan status kunci (usable/expired/dibatasi).</div>"
        }
        if !setCookies.isEmpty {
            html += "<h2>Cookie yang diberi halaman</h2><ul>"
            for c in Array(Set(setCookies)).sorted() { html += "<li><code>" + esc(String(c.prefix(200))) + "</code></li>" }
            html += "</ul>"
        }
        if !storageDiff.isEmpty {
            html += "<h2>Perubahan storage selama rekaman</h2><ul>"
            for line in storageDiff { html += "<li>" + esc(line) + "</li>" }
            html += "</ul>"
        }
        html += "<h2>Timeline (urut waktu)</h2><table><tr><th>Waktu</th><th>Jenis</th><th>Detail</th><th>Status</th></tr>"
        for e in events {
            let kindName: String
            switch e.kind {
            case .request: kindName = (e.method.isEmpty ? "Request" : e.method) + (e.drmLicense ? " · Lisensi DRM" : "")
            case .hmac: kindName = "HMAC"
            case .key: kindName = "Kunci"
            case .hash: kindName = "Hash"
            case .ws: kindName = "WS " + e.direction
            case .dom: kindName = "DOM"
            case .track: kindName = "Pelacak"
            case .sse: kindName = "SSE"
            case .eval: kindName = "Eval"
            case .wasm: kindName = "WASM"
            case .intercept: kindName = "Intercept"
            case .webrtc: kindName = "WebRTC"
            case .sw: kindName = "SW"
            case .idb: kindName = "IDB"
            case .perf: kindName = "Waterfall"
            case .drm: kindName = "DRM"
            case .permission: kindName = "Izin"
            case .console: kindName = "Console"
            case .storage: kindName = "Penyimpanan"
            }
            var oneLine = esc(e.url)
            if e.kind == .hmac { oneLine = esc(e.algo + " " + e.hash + " — " + String(e.message.prefix(120))) }
            if e.kind == .track || e.kind == .dom { oneLine = esc(String(e.message.prefix(160))) }
            if e.kind == .ws || e.kind == .sse { oneLine = esc(String(e.message.prefix(160))) }
            if e.kind == .eval || e.kind == .wasm || e.kind == .intercept { oneLine = esc(String(e.message.prefix(160))) }
            if e.kind == .webrtc || e.kind == .sw || e.kind == .idb { oneLine = esc(String(e.message.prefix(160))) }
            if e.kind == .drm { oneLine = esc(String(e.message.prefix(160))) }
            if e.kind == .permission || e.kind == .console || e.kind == .storage { oneLine = esc(String(e.message.prefix(160))) }
            if e.kind == .perf { oneLine = esc("Waterfall · " + String(e.perf?.resources.count ?? 0) + " resource") }
            if e.kind == .key { oneLine = esc(String(e.keyInfo.prefix(160))) }
            if e.kind == .hash { oneLine = esc(String(e.hex.prefix(80))) }
            var more = ""
            if !e.tokens.isEmpty {
                more += "<b>Token:</b><br>"
                for t in e.tokens { more += esc(t.kind + " · " + t.location + " · " + t.name + ": " + t.value) + "<br>" }
            }
            if e.kind == .drm {
                if !e.keyInfo.isEmpty { more += "<b>Sistem DRM:</b> <code>" + esc(e.keyInfo) + "</code><br>" }
                if !e.algo.isEmpty { more += "<b>Jenis:</b> <code>" + esc(e.algo) + "</code><br>" }
                if !e.hex.isEmpty { more += "<b>initData (hex):</b> <code>" + esc(e.hex) + "</code><br>" }
                if !e.drmKids.isEmpty { more += "<b>KID:</b> <code>" + esc(e.drmKids.joined(separator: ", ")) + "</code><br>" }
                if !e.drmSession.isEmpty { more += "<b>Sesi:</b> <code>" + esc(e.drmSession) + "</code><br>" }
            }
            if e.kind == .hmac {
                more += "<b>Pesan:</b> <code>" + esc(e.message) + "</code><br>"
                if !e.keyInfo.isEmpty { more += "<b>Kunci:</b> <code>" + esc(e.keyInfo) + "</code><br>" }
                if !e.hex.isEmpty { more += "<b>Hex:</b> <code>" + esc(e.hex) + "</code><br>" }
            }
            if let m = e.m3u8 {
                more += "<b>m3u8:</b> " + (m.isMaster ? "master · \(m.variants) varian" : "media · \(m.segments) segmen")
                if !m.tokenParams.isEmpty { more += " · token: " + esc(m.tokenParams.joined(separator: ", ")) }
                more += "<br>"
            }
            if !e.reqHeaders.isEmpty {
                more += "<b>Request header:</b><br>"
                for (k, v) in e.reqHeaders.sorted(by: { $0.key < $1.key }) { more += "<code>" + esc(k + ": " + v) + "</code><br>" }
            }
            if !e.reqBody.isEmpty { more += "<b>Request body:</b> <code>" + esc(String(e.reqBody.prefix(1000))) + "</code><br>" }
            if !e.resBody.isEmpty { more += "<b>Response:</b> <code>" + esc(String(e.resBody.prefix(1000))) + "</code><br>" }
            if !e.stack.isEmpty { more += "<b>Pemanggil:</b><br><code>" + esc(e.stack) + "</code><br>" }
            var detailCell = oneLine + (more.isEmpty ? "" : "<details><summary>Lihat detail</summary>" + more + "</details>")
            if e.flagged { detailCell = "⭐ " + detailCell }
            if !e.note.isEmpty { detailCell += "<br><b>Catatan:</b> " + esc(e.note) }
            html += "<tr><td>" + tf.string(from: e.time) + "</td><td>" + badge(e.kind, kindName) + "</td><td>" + detailCell + "</td><td>" + (e.status > 0 ? String(e.status) : "—") + "</td></tr>"
        }
        html += "</table><p class=\"sub\">Dibuat oleh MJR Browser · Rekam Forensik v1.0.97</p></body></html>"
        let name = "Forensik-" + host.replacingOccurrences(of: ".", with: "-") + "-" + stamp + ".html"
        let url = NativeForensicsStore.downloadsDirectory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: NativeForensicsStore.downloadsDirectory, withIntermediateDirectories: true)
            try Data(html.utf8).write(to: url)
            ForensicCustodyLog.append(action: "export", host: host, session: "live", eventCount: events.count)
            return url
        } catch { return nil }
    }

}
