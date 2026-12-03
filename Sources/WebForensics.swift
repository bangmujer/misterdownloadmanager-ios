import SwiftUI
import WebKit
import Foundation

// MARK: - Web Forensics (Perekam Forensik) — v1.0.95
//
// Records EVERYTHING a page does while recording is on, so the user can
// reverse-engineer how a site works: how its tokens are made, what method
// a token uses, who called it, how an HMAC is produced and who produced it.
//
// How it works:
// - A hook script (WebForensics.hookScript) is injected at document start
//   on every page, next to the DevTools bridge. It wraps window.fetch and
//   XMLHttpRequest (capturing the initiator stack at call time) and
//   crypto.subtle.sign / importKey / digest plus CryptoJS HMAC functions
//   (capturing the algorithm, the key material when imported, and the
//   exact message being signed). It does nothing while recording is off
//   (a single flag check), so there is no cost on normal browsing.
// - Events travel through the existing "mdmDevTools" message handler with
//   kind "forensic"; DevToolsRouter dispatches them to the session.
// - The native side analyses each request: it finds tokens (Authorization
//   header, query params, cookies, JSON bodies), decodes JWTs (alg, exp,
//   iss, sub), links a `sign`/`signature` parameter to the HMAC
//   computation that produced it (matching the hex/base64 output), and
//   parses .m3u8 playlists (variants, segments, token params).
// - Storage (cookies + localStorage + sessionStorage) is snapshotted when
//   recording starts and stops, and the diff is shown (what the login /
//   token flow stored).
//
// Honest limits: this records what the page does in the user's OWN
// browser (the same traffic DevTools shows). It cannot see traffic from
// other apps, cannot decrypt TLS, and cannot recover a key that the page
// never imports through WebCrypto/CryptoJS (e.g. a key baked into a
// compiled WASM module or fetched as an opaque blob stays opaque).

// MARK: - Models

enum ForensicEventKind: String, Codable {
    case request, hmac, key, hash, ws
}

struct TokenFinding: Identifiable, Codable {
    var id = UUID()
    var kind: String
    var location: String
    var name: String
    var value: String
    var detail: String
    var linkedHMAC: String?
}

struct M3U8Info: Codable {
    var variants: Int
    var segments: Int
    var tokenParams: [String]
    var isMaster: Bool
}

struct ForensicEvent: Identifiable, Codable {
    var id = UUID()
    var time = Date()
    var kind: ForensicEventKind
    var method: String = ""
    var url: String = ""
    var status: Int = 0
    var durationMs: Int = 0
    var reqHeaders: [String: String] = [:]
    var reqBody: String = ""
    var resHeaders: [String: String] = [:]
    var resBody: String = ""
    var mimeType: String = ""
    var stack: String = ""
    var algo: String = ""
    var hash: String = ""
    var keyInfo: String = ""
    var message: String = ""
    var hex: String = ""
    var b64: String = ""
    var direction: String = ""
    var tokens: [TokenFinding] = []
    var m3u8: M3U8Info?
}

// MARK: - Hook script

enum WebForensics {
    static let recordFlagOn = "window.__mdmForensicsOn = true; if (window.__mdmForensicsWatchCryptoJS) window.__mdmForensicsWatchCryptoJS();"
    static let recordFlagOff = "window.__mdmForensicsOn = false;"

    static let hookScript = """
    (function() {
      if (window.__mdmForensicsInstalled) return;
      window.__mdmForensicsInstalled = true;
      var NL = String.fromCharCode(10);
      function post(msg) {
        try { window.webkit.messageHandlers.mdmDevTools.postMessage(msg); } catch (e) {}
      }
      function on() { return window.__mdmForensicsOn === true; }
      function stackOf() {
        try {
          var s = new Error().stack || '';
          var lines = s.split(NL);
          var out = [];
          for (var i = 0; i < lines.length; i++) {
            var l = lines[i].trim();
            if (!l) continue;
            if (l.indexOf('mdmForensic') !== -1) continue;
            if (l.indexOf('stackOf') !== -1) continue;
            out.push(l);
            if (out.length >= 4) break;
          }
          return out.join(NL);
        } catch (e) { return ''; }
      }
      function shortStr(v, n) {
        try { var s = (typeof v === 'string') ? v : JSON.stringify(v); return (s || '').slice(0, n || 2000); } catch (e) { return ''; }
      }
      function hexOf(buf) {
        try {
          var b = new Uint8Array(buf);
          var h = '';
          for (var i = 0; i < b.length; i++) { var x = b[i].toString(16); h += (x.length === 1 ? '0' + x : x); }
          return h;
        } catch (e) { return ''; }
      }
      function b64Of(buf) {
        try {
          var b = new Uint8Array(buf);
          var s = '';
          for (var i = 0; i < b.length; i++) s += String.fromCharCode(b[i]);
          return btoa(s);
        } catch (e) { return ''; }
      }
      function readHeaders(input, opts) {
        var h = {};
        try {
          if (opts && opts.headers) {
            if (typeof opts.headers.forEach === 'function') { opts.headers.forEach(function(v, k) { h[k] = v; }); }
            else if (opts.headers instanceof Array) { opts.headers.forEach(function(p) { h[p[0]] = p[1]; }); }
            else { for (var hk in opts.headers) { h[hk] = opts.headers[hk]; } }
          }
          if (input && input.headers && typeof input.headers.forEach === 'function') {
            input.headers.forEach(function(v, k) { if (!(k in h)) h[k] = v; });
          }
        } catch (e) {}
        return h;
      }
      var origFetch = window.fetch;
      window.fetch = function mdmForensicFetch() {
        if (!on()) return origFetch.apply(this, arguments);
        var url = '', method = 'GET', reqHeaders = {}, reqBody = '';
        try {
          var input = arguments[0];
          url = (typeof input === 'string') ? input : (input && input.url) || '';
          var opts = arguments[1] || {};
          method = opts.method || (input && input.method) || 'GET';
          reqHeaders = readHeaders(input, opts);
          if (opts.body) reqBody = shortStr(opts.body, 4000);
          else if (input && input.body) { try { reqBody = shortStr(input.body, 4000); } catch (e0) {} }
        } catch (e) {}
        var stk = stackOf();
        var start = performance.now();
        return origFetch.apply(this, arguments).then(function(res) {
          var h = {};
          try { res.headers.forEach(function(v, k) { h[k] = v; }); } catch (e2) {}
          var mime = '';
          try { mime = res.headers.get('content-type') || ''; } catch (e3) {}
          var isM3U8 = String(url).indexOf('.m3u8') !== -1;
          var done = false;
          function send(status, body) {
            if (done) return; done = true;
            if (!on()) return;
            post({kind: 'forensic', type: 'request', method: method, url: String(url), status: status, duration: Math.round(performance.now() - start), reqHeaders: reqHeaders, reqBody: reqBody, resHeaders: h, resBody: body || '', mime: mime, stack: stk});
          }
          try {
            var p = res.clone().text();
            if (p && p.then) {
              p.then(function(t) { send(res.status, String(t).slice(0, isM3U8 ? 65536 : 20000)); }).catch(function() { send(res.status, ''); });
            }
          } catch (e4) {}
          setTimeout(function() { send(res.status, ''); }, 2000);
          return res;
        }).catch(function(err) {
          if (on()) post({kind: 'forensic', type: 'request', method: method, url: String(url), status: 0, duration: Math.round(performance.now() - start), reqHeaders: reqHeaders, reqBody: reqBody, resHeaders: {}, resBody: '', mime: '', stack: stk});
          throw err;
        });
      };
      var origOpen = XMLHttpRequest.prototype.open;
      var origSend = XMLHttpRequest.prototype.send;
      var origSetHeader = XMLHttpRequest.prototype.setRequestHeader;
      XMLHttpRequest.prototype.setRequestHeader = function(k, v) {
        try { this.__mdmFReqHeaders = this.__mdmFReqHeaders || {}; this.__mdmFReqHeaders[k] = v; } catch (e) {}
        return origSetHeader.apply(this, arguments);
      };
      XMLHttpRequest.prototype.open = function(method, url) {
        this.__mdmFMethod = method; this.__mdmFURL = url;
        return origOpen.apply(this, arguments);
      };
      XMLHttpRequest.prototype.send = function mdmForensicSend(body) {
        var xhr = this;
        if (!on()) return origSend.apply(this, arguments);
        var stk = stackOf();
        var start = performance.now();
        var reqBody = '';
        try { reqBody = (typeof body === 'string') ? body.slice(0, 4000) : (body ? '[binary]' : ''); } catch (e) {}
        function done() {
          var resHeaders = {};
          try {
            var raw = xhr.getAllResponseHeaders() || '';
            raw.split(NL).forEach(function(line) {
              var i = line.indexOf(':');
              if (i > 0) resHeaders[line.slice(0, i).trim()] = line.slice(i + 1).trim();
            });
          } catch (e2) {}
          var resBody = '';
          try { resBody = String(xhr.responseText || '').slice(0, 20000); } catch (e3) {}
          var mime = '';
          try { mime = xhr.getResponseHeader('Content-Type') || ''; } catch (e4) {}
          if (!on()) return;
          post({kind: 'forensic', type: 'request', method: xhr.__mdmFMethod || 'GET', url: String(xhr.__mdmFURL || ''), status: xhr.status || 0, duration: Math.round(performance.now() - start), reqHeaders: xhr.__mdmFReqHeaders || {}, reqBody: reqBody, resHeaders: resHeaders, resBody: resBody, mime: mime, stack: stk});
        }
        xhr.addEventListener('load', done);
        xhr.addEventListener('error', done);
        return origSend.apply(this, arguments);
      };
      function hookSubtle() {
        try {
          var subtle = window.crypto && window.crypto.subtle;
          if (!subtle || subtle.__mdmFHooked) return;
          subtle.__mdmFHooked = true;
          var origSign = subtle.sign.bind(subtle);
          subtle.sign = function mdmForensicSign(algo, key, data) {
            if (!on()) return origSign.apply(subtle, arguments);
            var stk = stackOf();
            var algoName = '', hashName = '';
            try { algoName = (typeof algo === 'string') ? algo : (algo && algo.name) || ''; hashName = (algo && algo.hash && algo.hash.name) || (typeof algo.hash === 'string' ? algo.hash : ''); if (!hashName && key && key.algorithm && key.algorithm.hash) hashName = key.algorithm.hash.name || ''; } catch (e) {}
            var keyInfo = '';
            try { keyInfo = key ? ((key.algorithm && key.algorithm.name) || '') + '/' + (key.type || '') + '/extractable=' + key.extractable : ''; } catch (e2) {}
            var msgText = '';
            try { msgText = new TextDecoder().decode(data).slice(0, 2000); } catch (e3) { try { msgText = '[binary ' + (data && data.byteLength) + 'B]'; } catch (e5) { msgText = '[binary]'; } }
            var p = origSign.apply(subtle, arguments);
            if (p && p.then) {
              p.then(function(sig) {
                if (!on()) return;
                post({kind: 'forensic', type: 'hmac', algo: algoName, hash: hashName, key: keyInfo, message: msgText, hex: hexOf(sig), b64: b64Of(sig), stack: stk});
              }).catch(function() {});
            }
            return p;
          };
          var origImport = subtle.importKey.bind(subtle);
          subtle.importKey = function mdmForensicImport(format, keyData, algo, extractable, usages) {
            var p = origImport.apply(subtle, arguments);
            if (on() && p && p.then) {
              var stk = stackOf();
              var kd = '';
              try {
                if (format === 'raw') { kd = new TextDecoder().decode(keyData).slice(0, 500); }
                else if (format === 'jwk') { kd = 'jwk kty=' + (keyData.kty || '') + ' kid=' + (keyData.kid || ''); }
                else { kd = format; }
              } catch (e) { kd = format; }
              var algoName = '';
              try { algoName = (typeof algo === 'string') ? algo : (algo && algo.name) || ''; } catch (e2) {}
              p.then(function() {
                if (!on()) return;
                post({kind: 'forensic', type: 'key', format: format, key: kd, algo: algoName, stack: stk});
              }).catch(function() {});
            }
            return p;
          };
          var origDigest = subtle.digest.bind(subtle);
          subtle.digest = function mdmForensicDigest(algo, data) {
            if (!on()) return origDigest.apply(subtle, arguments);
            var stk = stackOf();
            var algoName = '';
            try { algoName = (typeof algo === 'string') ? algo : (algo && algo.name) || ''; } catch (e) {}
            var p = origDigest.apply(subtle, arguments);
            if (p && p.then) {
              p.then(function(d) {
                if (!on()) return;
                post({kind: 'forensic', type: 'hash', algo: algoName, hex: hexOf(d), stack: stk});
              }).catch(function() {});
            }
            return p;
          };
        } catch (e) {}
      }
      hookSubtle();
      window.__mdmForensicsWatchCryptoJS = function() {
        var tries = 0;
        var timer = setInterval(function() {
          tries += 1;
          if (tries > 30) { clearInterval(timer); return; }
          try {
            var CJ = window.CryptoJS;
            if (!CJ || CJ.__mdmFHooked) return;
            CJ.__mdmFHooked = true;
            clearInterval(timer);
            ['HmacSHA1', 'HmacSHA256', 'HmacSHA512', 'HmacMD5'].forEach(function(fnName) {
              if (typeof CJ[fnName] !== 'function') return;
              var orig = CJ[fnName];
              CJ[fnName] = function() {
                var out = orig.apply(CJ, arguments);
                if (on()) {
                  var msgText = '', keyText = '';
                  try { msgText = String(arguments[0]); } catch (e) { msgText = '[object]'; }
                  try { keyText = String(arguments[1]); } catch (e2) { keyText = '[object]'; }
                  var hex = '';
                  try { hex = out.toString(); } catch (e3) {}
                  post({kind: 'forensic', type: 'hmac', algo: 'CryptoJS.' + fnName, hash: '', key: keyText.slice(0, 500), message: msgText.slice(0, 2000), hex: hex, b64: '', stack: stackOf()});
                }
                return out;
              };
            });
          } catch (e) {}
        }, 1000);
      };
      // ---- WebSocket: log frames in and out ----
      function hookWebSocket() {
        try {
          var OrigWS = window.WebSocket;
          if (!OrigWS || OrigWS.__mdmFHooked) return;
          OrigWS.__mdmFHooked = true;
          window.WebSocket = function(url, protocols) {
            var ws = protocols === undefined ? new OrigWS(url) : new OrigWS(url, protocols);
            var wsUrl = String(url);
            try {
              var origSend = ws.send.bind(ws);
              ws.send = function(data) {
                if (on()) {
                  var text = '';
                  try { text = (typeof data === 'string') ? data : JSON.stringify(data); } catch (e) { text = '[binary]'; }
                  post({kind: 'forensic', type: 'ws', direction: 'out', url: wsUrl, message: String(text).slice(0, 4000), stack: stackOf()});
                }
                return origSend(data);
              };
              ws.addEventListener('message', function(e) {
                if (!on()) return;
                var text = '';
                try { text = (typeof e.data === 'string') ? e.data : JSON.stringify(e.data); } catch (e2) { text = '[binary]'; }
                post({kind: 'forensic', type: 'ws', direction: 'in', url: wsUrl, message: String(text).slice(0, 4000), stack: ''});
              });
            } catch (e) {}
            return ws;
          };
          window.WebSocket.prototype = OrigWS.prototype;
          window.WebSocket.CONNECTING = OrigWS.CONNECTING;
          window.WebSocket.OPEN = OrigWS.OPEN;
          window.WebSocket.CLOSING = OrigWS.CLOSING;
          window.WebSocket.CLOSED = OrigWS.CLOSED;
        } catch (e) {}
      }
      hookWebSocket();
    })();
    """

    // MARK: - Analysis (native side)

    static func base64URLDecode(_ s: String) -> Data? {
        var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let pad = (4 - b64.count % 4) % 4
        b64 += String(repeating: "=", count: pad)
        return Data(base64Encoded: b64)
    }

    static func decodeJWT(_ token: String) -> (alg: String, exp: String, iss: String, sub: String, keys: Int)? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let headerData = base64URLDecode(String(parts[0])),
              let payloadData = base64URLDecode(String(parts[1])),
              let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else { return nil }
        let alg = header["alg"] as? String ?? "?"
        let iss = payload["iss"] as? String ?? ""
        let sub = payload["sub"] as? String ?? ""
        var exp = ""
        if let expNum = payload["exp"] as? NSNumber {
            let date = Date(timeIntervalSince1970: expNum.doubleValue)
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm"
            exp = f.string(from: date)
        }
        return (alg, exp, iss, sub, payload.count)
    }

    static func shortToken(_ value: String, limit: Int = 120) -> String {
        value.count > limit ? String(value.prefix(limit)) + "…" : value
    }

    /// Finds tokens in a request: Authorization header, query params,
    /// cookies, and JSON body fields. HMAC linking needs the HMAC events
    /// recorded so far (a sign value that equals a logged HMAC output).
    static func findTokens(in event: ForensicEvent, hmacEvents: [ForensicEvent]) -> [TokenFinding] {
        var out: [TokenFinding] = []
        func classify(_ value: String, location: String, name: String) {
            let v = value.trimmingCharacters(in: .whitespaces)
            guard v.count >= 8 else { return }
            if let jwt = decodeJWT(v) {
                var detail = "JWT · alg " + jwt.alg
                if !jwt.exp.isEmpty { detail += " · exp " + jwt.exp }
                if !jwt.iss.isEmpty { detail += " · iss " + jwt.iss }
                if !jwt.sub.isEmpty { detail += " · sub " + jwt.sub }
                out.append(TokenFinding(kind: "JWT", location: location, name: name, value: shortToken(v), detail: detail))
                return
            }
            let lower = v.lowercased()
            if let match = hmacEvents.first(where: { !$0.hex.isEmpty && $0.hex.lowercased() == lower || !$0.b64.isEmpty && $0.b64 == v }) {
                let caller = match.stack.split(separator: "\n").first.map(String.init) ?? ""
                out.append(TokenFinding(kind: "HMAC", location: location, name: name, value: shortToken(v),
                                        detail: match.algo + (match.hash.isEmpty ? "" : "-" + match.hash) + " · pesan: " + String(match.message.prefix(120)) + (caller.isEmpty ? "" : " · dibuat oleh: " + caller),
                                        linkedHMAC: match.id.uuidString))
                return
            }
            let lname = name.lowercased()
            if lname.contains("sign") || lname == "sig" || lname.contains("signature") {
                out.append(TokenFinding(kind: "Signature", location: location, name: name, value: shortToken(v),
                                        detail: "tanda tangan — HMAC pembuatnya tidak tertangkap (mungkin dibuat server-side atau sebelum rekam dimulai)"))
            } else if lname.contains("token") || lname.contains("auth") {
                out.append(TokenFinding(kind: "Token", location: location, name: name, value: shortToken(v), detail: ""))
            } else if lname.contains("key") {
                out.append(TokenFinding(kind: "API Key", location: location, name: name, value: shortToken(v), detail: ""))
            } else {
                out.append(TokenFinding(kind: "Token", location: location, name: name, value: shortToken(v), detail: ""))
            }
        }
        for (k, v) in event.reqHeaders {
            let lk = k.lowercased()
            if lk == "authorization" {
                if v.lowercased().hasPrefix("bearer ") { classify(String(v.dropFirst(7)), location: "Header: Authorization", name: "Bearer") }
                else if v.lowercased().hasPrefix("basic ") { out.append(TokenFinding(kind: "Basic auth", location: "Header: Authorization", name: "Basic", value: "••••••••", detail: "username:password (base64)")) }
                else { classify(v, location: "Header: Authorization", name: "Authorization") }
            } else if lk == "cookie" {
                for pair in v.split(separator: ";") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    guard kv.count == 2 else { continue }
                    let cname = String(kv[0]).trimmingCharacters(in: .whitespaces)
                    let lc = cname.lowercased()
                    if lc.contains("session") || lc.contains("token") || lc.contains("auth") || lc == "sid" {
                        out.append(TokenFinding(kind: "Session", location: "Cookie", name: cname, value: shortToken(String(kv[1])), detail: ""))
                    }
                }
            }
        }
        if let url = URL(string: event.url), let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for item in items {
                guard let value = item.value, !value.isEmpty else { continue }
                let lname = item.name.lowercased()
                if ["token", "access_token", "id_token", "sign", "signature", "sig", "auth", "api_key", "apikey", "key", "session", "sid", "t", "st", "psign"].contains(lname) {
                    classify(value, location: "Query: " + item.name, name: item.name)
                }
            }
        }
        for body in [event.reqBody, event.resBody] where !body.isEmpty {
            guard let data = body.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            func walk(_ obj: [String: Any], depth: Int) {
                guard depth < 3 else { return }
                for (k, v) in obj {
                    let lk = k.lowercased()
                    if lk.contains("token") || lk.contains("sign") || lk == "sig" || lk.contains("signature") {
                        if let s = v as? String { classify(s, location: "Body JSON", name: k) }
                    } else if let nested = v as? [String: Any] { walk(nested, depth: depth + 1) }
                }
            }
            walk(json, depth: 0)
        }
        return out
    }

    static func parseM3U8(body: String, url: URL) -> M3U8Info? {
        guard body.hasPrefix("#EXTM3U") else { return nil }
        var variants = 0
        var segments = 0
        for line in body.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("#EXT-X-STREAM-INF") { variants += 1 }
            else if !t.isEmpty && !t.hasPrefix("#") { segments += 1 }
        }
        let tokenParams = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .compactMap { item -> String? in
                guard let v = item.value, !v.isEmpty else { return nil }
                return item.name + "=" + shortToken(v, limit: 40)
            }
        return M3U8Info(variants: variants, segments: segments, tokenParams: tokenParams, isMaster: variants > 0)
    }
}

// MARK: - Session state + recording control

extension BrowserSession {
    static let forensicEventCap = 500

    func appendForensic(body: [String: Any]) {
        guard forensicRecording else { return }
        let type = body["type"] as? String ?? "request"
        var event = ForensicEvent(
            kind: type == "hmac" ? .hmac : type == "key" ? .key : type == "hash" ? .hash : type == "ws" ? .ws : .request,
            method: body["method"] as? String ?? "",
            url: body["url"] as? String ?? "",
            status: (body["status"] as? NSNumber)?.intValue ?? 0,
            durationMs: (body["duration"] as? NSNumber)?.intValue ?? 0,
            reqHeaders: DevToolsRouter.stringDict(body["reqHeaders"]),
            reqBody: body["reqBody"] as? String ?? "",
            resHeaders: DevToolsRouter.stringDict(body["resHeaders"]),
            resBody: body["resBody"] as? String ?? "",
            mimeType: body["mime"] as? String ?? "",
            stack: body["stack"] as? String ?? "",
            algo: body["algo"] as? String ?? "",
            hash: body["hash"] as? String ?? "",
            keyInfo: body["key"] as? String ?? "",
            message: body["message"] as? String ?? "",
            hex: body["hex"] as? String ?? "",
            b64: body["b64"] as? String ?? "",
            direction: body["direction"] as? String ?? "")
        if event.kind == .request {
            let hmacs = forensicEvents.filter { $0.kind == .hmac }
            event.tokens = WebForensics.findTokens(in: event, hmacEvents: hmacs)
            if event.url.contains(".m3u8"), let url = URL(string: event.url) {
                event.m3u8 = WebForensics.parseM3U8(body: event.resBody, url: url)
            }
        }
        if forensicEvents.count >= Self.forensicEventCap { forensicEvents.removeFirst(forensicEvents.count - Self.forensicEventCap + 1) }
        forensicEvents.append(event)
    }

    func startForensicRecording() {
        forensicEvents = []
        forensicStorageDiff = []
        forensicStartTime = Date()
        forensicRecording = true
        fetchStorageDump { [weak self] cookies, local, session in
            DispatchQueue.main.async { self?.forensicStorageBefore = (cookies, local, session) }
        }
        evaluateJS(WebForensics.recordFlagOn, completion: nil)
    }

    func stopForensicRecording() {
        evaluateJS(WebForensics.recordFlagOff, completion: nil)
        forensicRecording = false
        fetchStorageDump { [weak self] cookies, local, session in
            DispatchQueue.main.async {
                guard let self = self else { return }
                var diff: [String] = []
                if let before = self.forensicStorageBefore {
                    for (k, v) in local where before.1[k] != v { diff.append("localStorage +/ubah: " + k + " = " + String(v.prefix(80))) }
                    for k in before.1.keys where local[k] == nil { diff.append("localStorage hapus: " + k) }
                    for (k, v) in session where before.2[k] != v { diff.append("sessionStorage +/ubah: " + k + " = " + String(v.prefix(80))) }
                    for k in before.2.keys where session[k] == nil { diff.append("sessionStorage hapus: " + k) }
                    if before.0 != cookies { diff.append("cookies berubah (lihat DevTools > Storage untuk detail)") }
                }
                self.forensicStorageDiff = diff
            }
        }
    }

    func reapplyForensicsFlag(to webView: WKWebView) {
        guard forensicRecording else { return }
        webView.evaluateJavaScript(WebForensics.recordFlagOn, completionHandler: nil)
    }

    func exportStorage(completion: @escaping (URL?) -> Void) {
        let host = URL(string: selectedTab?.urlString ?? "")?.host ?? "web"
        fetchStorageDump { cookies, local, session in
            DispatchQueue.main.async {
                completion(StorageExporter.export(cookies: cookies, local: local, session: session, host: host))
            }
        }
    }

    func exportForensics() -> URL? {        struct Report: Codable {
            var page: String
            var startedAt: Date
            var exportedAt: Date
            var events: [ForensicEvent]
            var storageDiff: [String]
        }
        let report = Report(
            page: selectedTab?.urlString ?? "",
            startedAt: forensicStartTime ?? Date(),
            exportedAt: Date(),
            events: forensicEvents,
            storageDiff: forensicStorageDiff)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(report) else { return nil }
        let host = (URL(string: selectedTab?.urlString ?? "")?.host ?? "web").replacingOccurrences(of: ".", with: "-")
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        let stamp = f.string(from: Date())
        let name = "Forensik-" + host + "-" + stamp + ".json"
        let url = DownloadStore.downloadsDirectory().appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: DownloadStore.downloadsDirectory(), withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        } catch { return nil }
    }
}

// MARK: - Timeline UI

struct ForensicsView: View {
    @ObservedObject var session: BrowserSession
    @State private var filter = "Semua"
    @State private var expanded: Set<UUID> = []
    @State private var exportURL: URL?
    @State private var showShare = false
    @State private var sentEndpoints: Set<String> = []

    private var filters: [String] { ["Semua", "Request", "Token", "HMAC", "Media", "WebSocket", "Kunci"] }

    private var endpoints: [ApiEndpoint] {
        EndpointExtractor.extract(from: session.forensicEvents, pageHost: URL(string: session.selectedTab?.urlString ?? "")?.host)
    }

    private var filtered: [ForensicEvent] {
        switch filter {
        case "Request": return session.forensicEvents.filter { $0.kind == .request }
        case "Token": return session.forensicEvents.filter { !$0.tokens.isEmpty }
        case "HMAC": return session.forensicEvents.filter { $0.kind == .hmac }
        case "Media": return session.forensicEvents.filter { $0.m3u8 != nil || $0.url.contains(".m3u8") }
        case "WebSocket": return session.forensicEvents.filter { $0.kind == .ws }
        case "Kunci": return session.forensicEvents.filter { $0.kind == .key || $0.kind == .hash }
        default: return session.forensicEvents
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    if session.forensicRecording {
                        Label("Merekam…", systemImage: "record.circle.fill")
                            .foregroundStyle(.red)
                    } else {
                        Label(session.forensicEvents.isEmpty ? "Belum merekam" : "Rekaman berhenti", systemImage: "record.circle")
                            .foregroundStyle(.secondary)
                    }
                    Text("\(session.forensicEvents.count) event")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(session.forensicRecording ? "Berhenti" : "Mulai Rekam") {
                        if session.forensicRecording { session.stopForensicRecording() } else { session.startForensicRecording() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
                if !session.forensicStorageDiff.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Yang disimpan halaman selama rekaman:").font(.caption).bold()
                        ForEach(session.forensicStorageDiff, id: \.self) { line in
                            Text(line).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(filters, id: \.self) { f in
                            Button(f) { filter = f }
                                .buttonStyle(.bordered)
                                .tint(filter == f ? .accentColor : .secondary)
                        }
                    }
                    .padding(.horizontal)
                }
                .padding(.bottom, 8)
                if session.forensicEvents.isEmpty {
                    Spacer()
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass.circle").font(.largeTitle).foregroundStyle(.secondary)
                        Text("Ketuk Mulai Rekam, lalu pakai halaman seperti biasa: buka link, login, putar video.")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 32)
                        Text("Semua request, token, HMAC, dan playlist m3u8 akan dicatat di sini.")
                            .font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 32)
                    }
                    Spacer()
                } else {
                    List {
                        if !endpoints.isEmpty {
                            Section("Endpoint API (\(endpoints.count))") {
                                ForEach(endpoints) { ep in
                                    HStack(alignment: .top, spacing: 8) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(ep.method + " " + ep.baseURL).font(.caption).lineLimit(2).textSelection(.enabled)
                                            Text((ep.queryNames.isEmpty ? "tanpa parameter" : "param: " + ep.queryNames.joined(separator: ", ")) + " · \(ep.count)x")
                                                .font(.caption2).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Button(sentEndpoints.contains(ep.id) ? "Terkirim ✓" : "Ke API Tester") {
                                            _ = EndpointExtractor.sendToApiTester(ep)
                                            sentEndpoints.insert(ep.id)
                                        }
                                        .buttonStyle(.bordered)
                                        .disabled(sentEndpoints.contains(ep.id))
                                        .font(.caption)
                                    }
                                }
                            }
                        }
                        Section("Timeline") {
                            ForEach(filtered) { event in
                                DisclosureGroup(isExpanded: Binding(
                                    get: { expanded.contains(event.id) },
                                    set: { isOn in if isOn { expanded.insert(event.id) } else { expanded.remove(event.id) } }
                                )) {
                                    ForensicDetailView(event: event)
                                } label: {
                                    ForensicRowView(event: event)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
                if !session.forensicEvents.isEmpty {
                    HStack {
                        Button("Ekspor JSON") {
                            exportURL = session.exportForensics()
                            showShare = exportURL != nil
                        }
                        .buttonStyle(.bordered)
                        Button("Ekspor storage") {
                            session.exportStorage { url in
                                exportURL = url
                                showShare = url != nil
                            }
                        }
                        .buttonStyle(.bordered)
                        Spacer()
                        Text("Tersimpan di Downloads (tab Files)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding()
                }
            }
            .navigationTitle("Rekam Forensik")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showShare) {
                if let url = exportURL { ShareLink(item: url) { Label("Bagikan laporan forensik", systemImage: "square.and.arrow.up") }.presentationDetents([.medium]) }
            }
        }
    }
}

private struct ForensicRowView: View {
    var event: ForensicEvent

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline).lineLimit(2)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Text(timeString).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var icon: String {
        switch event.kind {
        case .request: return event.m3u8 != nil ? "play.rectangle" : "arrow.left.arrow.right"
        case .hmac: return "key.fill"
        case .key: return "key"
        case .hash: return "number"
        case .ws: return "cable.connector"
        }
    }

    private var tint: Color {
        switch event.kind {
        case .request: return event.m3u8 != nil ? .purple : .blue
        case .hmac: return .orange
        case .key: return .green
        case .hash: return .gray
        case .ws: return .teal
        }
    }

    private var title: String {
        switch event.kind {
        case .request:
            let host = URL(string: event.url)?.host ?? event.url
            let path = URL(string: event.url)?.path ?? ""
            return event.method + " " + host + path
        case .hmac:
            return (event.algo.isEmpty ? "HMAC" : event.algo) + (event.hash.isEmpty ? "" : "-" + event.hash)
        case .key:
            return "Kunci diimpor · " + (event.algo.isEmpty ? "" : event.algo)
        case .hash:
            return "Hash · " + (event.algo.isEmpty ? "" : event.algo)
        case .ws:
            let arrow = event.direction == "out" ? "→" : "←"
            return "WS " + arrow + " " + (URL(string: event.url)?.host ?? event.url)
        }
    }

    private var subtitle: String {
        switch event.kind {
        case .request:
            var bits: [String] = []
            if event.status > 0 { bits.append("HTTP \(event.status)") }
            if let m = event.m3u8 { bits.append(m.isMaster ? "m3u8 master · \(m.variants) varian" : "m3u8 · \(m.segments) segmen") }
            if !event.tokens.isEmpty { bits.append(event.tokens.map { $0.kind }.joined(separator: ", ")) }
            return bits.isEmpty ? event.url : bits.joined(separator: " · ")
        case .hmac:
            return "pesan: " + String(event.message.prefix(90))
        case .key:
            return String(event.keyInfo.prefix(90))
        case .hash:
            return String(event.hex.prefix(40))
        case .ws:
            return String(event.message.prefix(90))
        }
    }

    private var timeString: String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: event.time)
    }
}

private struct ForensicDetailView: View {
    var event: ForensicEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !event.stack.isEmpty {
                DetailSection(title: "Siapa yang memanggil") {
                    Text(event.stack).font(.caption2).textSelection(.enabled)
                }
            }
            if !event.tokens.isEmpty {
                DetailSection(title: "Token yang ditemukan") {
                    ForEach(event.tokens) { t in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.kind + " · " + t.location + " · " + t.name).font(.caption).bold()
                            Text(t.value).font(.caption2).textSelection(.enabled)
                            if !t.detail.isEmpty { Text(t.detail).font(.caption2).foregroundStyle(.secondary) }
                        }
                        .padding(.bottom, 4)
                    }
                }
            }
            if event.kind == .hmac {
                DetailSection(title: "HMAC — cara dibuat") {
                    if !event.keyInfo.isEmpty { Text("Kunci: " + event.keyInfo).font(.caption2) }
                    if !event.message.isEmpty { Text("Pesan yang ditandatangani:").font(.caption2).bold(); Text(event.message).font(.caption2).textSelection(.enabled) }
                    if !event.hex.isEmpty { Text("Hasil (hex): " + event.hex).font(.caption2).textSelection(.enabled) }
                    if !event.b64.isEmpty { Text("Hasil (base64): " + event.b64).font(.caption2).textSelection(.enabled) }
                }
            }
            if event.kind == .key {
                DetailSection(title: "Kunci — dari mana") {
                    Text(event.keyInfo).font(.caption2).textSelection(.enabled)
                }
            }
            if event.kind == .ws {
                DetailSection(title: "Pesan WebSocket (\(event.direction == "out" ? "dikirim" : "diterima"))") {
                    Text(event.url).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                    if !event.message.isEmpty { Text(event.message).font(.caption2).textSelection(.enabled) }
                    Button("Salin pesan") { UIPasteboard.general.string = event.message }
                }
            }
            if let m = event.m3u8 {
                DetailSection(title: "Playlist m3u8") {
                    Text(m.isMaster ? "Master playlist · \(m.variants) varian kualitas" : "Media playlist · \(m.segments) segmen").font(.caption2)
                    ForEach(m.tokenParams, id: \.self) { p in Text("token di URL: " + p).font(.caption2).textSelection(.enabled) }
                }
            }
            if event.kind == .request {
                if !event.reqHeaders.isEmpty {
                    DetailSection(title: "Request header") {
                        ForEach(event.reqHeaders.sorted(by: { $0.key < $1.key }), id: \.key) { k, v in
                            Text(k + ": " + v).font(.caption2).textSelection(.enabled)
                        }
                    }
                }
                if !event.reqBody.isEmpty {
                    DetailSection(title: "Request body") { Text(event.reqBody).font(.caption2).textSelection(.enabled) }
                }
                if event.status > 0 {
                    DetailSection(title: "Response (\(event.status), \(event.durationMs) ms)") {
                        if !event.resBody.isEmpty { Text(String(event.resBody.prefix(2000))).font(.caption2).textSelection(.enabled) }
                    }
                }
                Text(event.url).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct DetailSection<Content: View>: View {
    var title: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).bold().foregroundStyle(.secondary)
            content()
        }
    }
}
