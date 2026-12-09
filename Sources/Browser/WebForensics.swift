import SwiftUI
import WebKit
import Foundation
import CryptoKit
import UniformTypeIdentifiers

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
// - Events travel through the existing "mjrDevTools" message handler with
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
    case request, hmac, key, hash, ws, dom, track, sse, eval, wasm, intercept, webrtc, sw, idb, perf, drm, permission, console, storage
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
    var drm: String = ""
    var drmKeyURI: String = ""
    var drmKeyIV: String = ""
}

/// One performance / waterfall snapshot (v1.0.99): navigation timing +
/// up to 200 resource entries, captured by the hook's perfSnapshot().
struct PerfSnapshot: Codable {
    struct Navigation: Codable {
        var url: String = ""
        var start: Int = 0
        var dur: Int = 0
        var dcl: Int = 0
        var load: Int = 0
        var tx: Int = 0
    }
    struct Resource: Codable {
        var name: String = ""
        var type: String = ""
        var start: Int = 0
        var dur: Int = 0
        var tx: Int = 0
        var body: Int = 0
    }
    var navigation: Navigation?
    var resources: [Resource] = []
}

/// Step-by-step recipe for how one token was made (v1.0.99): assembled
/// from the token finding + its linked HMAC event + the key-import event
/// in the same website's recording. Viewable in the app and exportable.
struct TokenRecipe {
    var title: String
    var steps: [String]
    var canRegenerate: Bool
    var key: String = ""
    var algo: String = ""
    var messageTemplate: String = ""
    var markdown: String {
        var md = "# " + title + "\n\n"
        for (i, s) in steps.enumerated() { md += "\(i + 1). " + s + "\n" }
        md += "\n_Dibuat dari rekaman MJR Browser — resep ini hanya berlaku untuk sesi sendiri._\n"
        return md
    }
}

/// One intercept / breakpoint rule (v1.0.98). `match` is a URL substring.
/// mode intercept: the action runs silently on every match. mode
/// breakpoint: the request pauses until the user releases or cancels it.
/// action replaceResponse only applies to fetch (XHR cannot substitute a
/// response); the other actions apply to fetch and XHR.
enum InterceptMode: String, Codable, CaseIterable {
    case intercept, breakpoint
}

enum InterceptAction: String, Codable, CaseIterable {
    case block, replaceURL, setHeader, replaceBody, replaceResponse
}

struct InterceptRule: Identifiable, Codable {
    var id = UUID()
    var name: String
    var match: String
    var mode: InterceptMode = .intercept
    var action: InterceptAction = .block
    var value: String = ""
    var header: String = ""
    var enabled = true

    var modeLabel: String { mode == .intercept ? "Intercept" : "Breakpoint" }
    var actionLabel: String {
        switch action {
        case .block: return "Blokir request"
        case .replaceURL: return "Ganti URL"
        case .setHeader: return "Set header"
        case .replaceBody: return "Ganti body"
        case .replaceResponse: return "Ganti respons"
        }
    }
}

/// Diff between two recordings (baseline vs current): what appeared and
/// what disappeared — endpoints, token values, cookie names, HMAC algos.
struct ForensicDiff {
    var endpointsAdded: [String]
    var endpointsRemoved: [String]
    var tokensAdded: [String]
    var cookiesAdded: [String]
    var hmacAdded: [String]
    // v1.2.52 (item 5): perubahan header/body per endpoint. Hanya kunci
    // endpoint + nama header yang disimpan — nilai tidak pernah dicetak,
    // jadi secret tidak bisa bocor lewat ringkasan diff.
    var headersAdded: [String]
    var headersRemoved: [String]
    var headersChanged: [String]
    var bodiesChanged: [String]

    static func endpointKey(_ e: ForensicEvent) -> String? {
        guard let url = URL(string: e.url), let host = url.host else { return nil }
        return e.method.uppercased() + " " + host + url.path
    }

    static func hashBody(_ s: String) -> String {
        let digest = SHA256.hash(data: Data(s.prefix(20000).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func compute(baseline: [ForensicEvent], current: [ForensicEvent]) -> ForensicDiff {
        func endpoints(_ events: [ForensicEvent]) -> Set<String> {
            Set(events.filter { $0.kind == .request }.compactMap { e -> String? in
                guard let url = URL(string: e.url), let host = url.host else { return nil }
                return e.method.uppercased() + " " + host + url.path
            })
        }
        func tokens(_ events: [ForensicEvent]) -> Set<String> {
            Set(events.flatMap { $0.tokens.map { $0.kind + ": " + $0.name + "=" + String($0.value.prefix(24)) } })
        }
        func cookies(_ events: [ForensicEvent]) -> Set<String> {
            var names = Set<String>()
            for e in events where e.kind == .request {
                for (k, v) in e.resHeaders where k.lowercased() == "set-cookie" {
                    if let name = v.split(separator: "=", maxSplits: 1).first { names.insert(String(name)) }
                }
                if let cookie = e.reqHeaders.first(where: { $0.key.lowercased() == "cookie" })?.value {
                    for part in cookie.split(separator: ";") {
                        if let name = part.split(separator: "=", maxSplits: 1).first { names.insert(String(name).trimmingCharacters(in: .whitespaces)) }
                    }
                }
            }
            return names
        }
        func hmacs(_ events: [ForensicEvent]) -> Set<String> {
            Set(events.filter { $0.kind == .hmac }.map { $0.algo + " " + $0.hash })
        }
        let bE = endpoints(baseline), cE = endpoints(current)
        let bT = tokens(baseline), cT = tokens(current)
        let bC = cookies(baseline), cC = cookies(current)
        let bH = hmacs(baseline), cH = hmacs(current)
        // Header/body per endpoint (event terakhir per kunci yang dipakai).
        func headerMap(_ events: [ForensicEvent]) -> [String: [String: String]] {
            var out: [String: [String: String]] = [:]
            for e in events where e.kind == .request {
                guard let key = Self.endpointKey(e) else { continue }
                var h: [String: String] = [:]
                for (k, v) in e.reqHeaders { h["req." + k.lowercased()] = v }
                for (k, v) in e.resHeaders { h["res." + k.lowercased()] = v }
                out[key] = h
            }
            return out
        }
        func bodyMap(_ events: [ForensicEvent]) -> [String: String] {
            var out: [String: String] = [:]
            for e in events where e.kind == .request {
                guard let key = Self.endpointKey(e) else { continue }
                out[key] = Self.hashBody(e.reqBody) + "|" + Self.hashBody(e.resBody)
            }
            return out
        }
        let bHM = headerMap(baseline), cHM = headerMap(current)
        var hAdd: [String] = [], hRem: [String] = [], hChg: [String] = []
        for key in Set(bHM.keys).union(cHM.keys) {
            let b = bHM[key] ?? [:], c = cHM[key] ?? [:]
            for name in Set(c.keys).subtracting(b.keys) { hAdd.append(key + " — " + name) }
            for name in Set(b.keys).subtracting(c.keys) { hRem.append(key + " — " + name) }
            for name in Set(b.keys).intersection(c.keys) where b[name] != c[name] { hChg.append(key + " — " + name + " (nilai berubah)") }
        }
        let bBM = bodyMap(baseline), cBM = bodyMap(current)
        var bChg: [String] = []
        for key in Set(bBM.keys).intersection(cBM.keys) where bBM[key] != cBM[key] { bChg.append(key) }
        return ForensicDiff(
            endpointsAdded: Array(cE.subtracting(bE)).sorted(),
            endpointsRemoved: Array(bE.subtracting(cE)).sorted(),
            tokensAdded: Array(cT.subtracting(bT)).sorted(),
            cookiesAdded: Array(cC.subtracting(bC)).sorted(),
            hmacAdded: Array(cH.subtracting(bH)).sorted(),
            headersAdded: hAdd.sorted(),
            headersRemoved: hRem.sorted(),
            headersChanged: hChg.sorted(),
            bodiesChanged: bChg.sorted())
    }

    var isEmpty: Bool {
        endpointsAdded.isEmpty && endpointsRemoved.isEmpty && tokensAdded.isEmpty && cookiesAdded.isEmpty && hmacAdded.isEmpty
        && headersAdded.isEmpty && headersRemoved.isEmpty && headersChanged.isEmpty && bodiesChanged.isEmpty
    }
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
    var bpId: String = ""
    var tokens: [TokenFinding] = []
    var m3u8: M3U8Info?
    var finalURL: String = ""
    var redirected: Bool = false
    var isGraphQL: Bool = false
    var gqlOperation: String = ""
    var isMedia: Bool = false
    var drmKids: [String] = []
    var drmSystem: String = ""
    var drmSession: String = ""
    var drmLicense: Bool = false
    var challengeProto: String = ""
    var frame: String = ""
    var videoState: String = ""
    var perf: PerfSnapshot?
    var screenshot: String = ""
    // v1.2.52 (R2-8): anotasi lokal user — tidak ikut diff/pembanding.
    var flagged: Bool = false
    var note: String = ""
}

// MARK: - Hook script

enum WebForensics {
    static let recordFlagOn = "window.__mjrForensicsOn = true; if (window.__mjrForensicsWatchCryptoJS) window.__mjrForensicsWatchCryptoJS(); if (window.__mjrForensicsDomSnapshot) window.__mjrForensicsDomSnapshot(); if (window.__mjrForensicsHookEval) window.__mjrForensicsHookEval(); if (window.__mjrForensicsHookRTC) window.__mjrForensicsHookRTC(); if (window.__mjrForensicsHookIDB) window.__mjrForensicsHookIDB(); if (window.__mjrForensicsSwSnapshot) window.__mjrForensicsSwSnapshot(); if (window.__mjrForensicsPerfSnapshot) window.__mjrForensicsPerfSnapshot();"
    static let recordFlagOff = "window.__mjrForensicsOn = false; if (window.__mjrForensicsUnhookEval) window.__mjrForensicsUnhookEval(); if (window.__mjrForensicsUnhookRTC) window.__mjrForensicsUnhookRTC(); if (window.__mjrForensicsUnhookIDB) window.__mjrForensicsUnhookIDB();"

    static let hookScript = """
    (function() {
      if (window.__mjrForensicsInstalled) return;
      window.__mjrForensicsInstalled = true;
      var NL = String.fromCharCode(10);
      function videoStateStr() {
        try {
          var v = document.querySelector('video');
          if (!v) return '';
          var w = v.videoWidth || 0;
          var h = v.videoHeight || 0;
          var t = 0; try { t = v.currentTime || 0; } catch (e) {}
          var d = 0; try { d = v.duration || 0; } catch (e2) {}
          var paused = true; try { paused = !!v.paused; } catch (e3) {}
          var rs = 0; try { rs = v.readyState || 0; } catch (e4) {}
          return 't=' + (Math.round(t * 10) / 10) + '/' + Math.round(d) + 's ' + (paused ? 'jeda' : 'jalan') + ' ' + w + 'x' + h + ' rs' + rs;
        } catch (e) { return ''; }
      }
      function mjrShowDrmBanner() {
        try {
          if (window.__mjrDrmBannerShown || !document.body) return;
          window.__mjrDrmBannerShown = true;
          var b = document.createElement('div');
          b.setAttribute('data-mjr-drm-banner', '1');
          b.style.cssText = 'position:fixed;top:8px;right:8px;z-index:2147483647;background:#7c3aed;color:#fff;font:600 12px/1.4 -apple-system,sans-serif;padding:6px 10px;border-radius:8px;box-shadow:0 2px 8px rgba(0,0,0,0.3);max-width:220px;';
          b.textContent = 'DRM terdeteksi — rekaman forensik aktif';
          var x = document.createElement('span');
          x.textContent = ' ✕';
          x.style.cssText = 'cursor:pointer;margin-left:6px;';
          x.addEventListener('click', function() { try { b.remove(); } catch (e) {} });
          b.appendChild(x);
          document.body.appendChild(b);
        } catch (e) {}
      }
      function post(msg) {
        try {
          if (msg && msg.type === 'drm') {
            msg.frame = (window === window.top) ? '' : location.href;
            msg.videoState = videoStateStr();
            if (on()) mjrShowDrmBanner();
          }
          window.webkit.messageHandlers.mjrDevTools.postMessage(msg);
        } catch (e) {}
      }
      function on() { return window.__mjrForensicsOn === true; }
      function stackOf() {
        try {
          var s = new Error().stack || '';
          var lines = s.split(NL);
          var out = [];
          for (var i = 0; i < lines.length; i++) {
            var l = lines[i].trim();
            if (!l) continue;
            if (l.indexOf('mjrForensic') !== -1) continue;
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
      // ---- Intercept & breakpoint (v1.0.98): rules come from native as
      // window.__mjrInterceptRules (array of {id,name,match,mode,action,
      // value,header,enabled}); __mjrInterceptOn is the master switch.
      // Only fetch/XHR can be intercepted — navigation, images, scripts
      // and WebSocket loads never pass through here.
      var bpSeq = 0;
      var bpPending = {};
      var bpPendingXHR = {};
      function findRule(url, method, kind) {
        try {
          if (!window.__mjrInterceptOn || !window.__mjrInterceptRules) return null;
          for (var r = 0; r < window.__mjrInterceptRules.length; r++) {
            var rule = window.__mjrInterceptRules[r];
            if (!rule.enabled || rule.mode !== kind) continue;
            if (String(url).indexOf(rule.match) !== -1) return rule;
          }
        } catch (e) {}
        return null;
      }
      function applyInterceptRule(rule, url, method, headers, body) {
        var out = { url: url, method: method, headers: headers, body: body, blocked: false, changed: [], changedHeader: null };
        try {
          if (rule.action === 'block') { out.blocked = true; return out; }
          if (rule.action === 'replaceURL' && rule.value) { out.url = rule.value; out.changed.push('URL diganti'); }
          if (rule.action === 'setHeader' && rule.header) {
            var nh = {};
            for (var k in headers) { nh[k] = headers[k]; }
            nh[rule.header] = rule.value || '';
            out.headers = nh;
            out.changedHeader = { name: rule.header, value: rule.value || '' };
            out.changed.push('header ' + rule.header + ' diset');
          }
          if (rule.action === 'replaceBody' && rule.value !== undefined && rule.value !== null) { out.body = rule.value; out.changed.push('body diganti'); }
          if (rule.action === 'replaceResponse') { out.changed.push('respons diganti (fetch saja)'); }
        } catch (e) {}
        return out;
      }
      function breakpointFetch(rule, url, method, headers, rawBody, dispBody, stk) {
        var id = 'bp' + (++bpSeq) + '_' + Date.now();
        return new Promise(function(resolve, reject) {
          bpPending[id] = { resolve: resolve, reject: reject, rule: rule, url: url, method: method, headers: headers, body: rawBody };
          post({kind: 'forensic', type: 'breakpoint', bpId: id, method: method, url: String(url), reqHeaders: headers, reqBody: dispBody, message: rule.name, stack: stk});
          setTimeout(function() {
            if (bpPending[id]) { delete bpPending[id]; resolve({ url: url, method: method, headers: headers, body: rawBody }); }
          }, 60000);
        });
      }
      function resolveXHRBreakpoint(id, action, newUrl, newHeaders, newBody) {
        var p = bpPendingXHR[id];
        if (!p) return;
        delete bpPendingXHR[id];
        if (action === 'cancel') {
          try { p.xhr.dispatchEvent(new Event('error')); } catch (e) {}
          return;
        }
        try {
          if (newUrl) { origOpen.call(p.xhr, p.xhr.__mjrFMethod || 'GET', newUrl); p.xhr.__mjrFURL = newUrl; }
          if (newHeaders) {
            p.xhr.__mjrFReqHeaders = p.xhr.__mjrFReqHeaders || {};
            for (var hk in newHeaders) { origSetHeader.call(p.xhr, hk, newHeaders[hk]); p.xhr.__mjrFReqHeaders[hk] = newHeaders[hk]; }
          }
          origSend.call(p.xhr, (newBody === undefined || newBody === null) ? p.body : newBody);
        } catch (e) {}
      }
      window.__mjrBreakpointResolve = function(id, action, newUrl, newHeaders, newBody, changedHeaders) {
        var p = bpPending[id];
        if (p) {
          delete bpPending[id];
          if (action === 'cancel') { p.reject(new Error('Cancelled by breakpoint')); return; }
          p.resolve({ url: newUrl || p.url, method: p.method, headers: newHeaders || p.headers, body: (newBody === undefined || newBody === null) ? p.body : newBody });
          return;
        }
        resolveXHRBreakpoint(id, action, newUrl, changedHeaders, newBody);
      };
      var origFetch = window.fetch;
      // ---- Protobuf summary (v1.0.100, item 3): ringkasan struktur field
      // dari body request biner (challenge lisensi Widevine = SignedMessage
      // protobuf). Hanya ringkasan — nilai mentah panjang tidak ikut.
      function mjrProtoSummary(buf) {
        try {
          var b = new Uint8Array(buf);
          if (b.length < 4 || b.length > 65536) return '';
          var out = [];
          var pos = 0;
          var fields = 0;
          while (pos < b.length && fields < 20) {
            var tag = b[pos++];
            if (tag === 0) return '';
            var num = tag >> 3;
            var wire = tag & 7;
            if (num === 0 || num > 536870911) return '';
            if (wire === 0) {
              var v = 0; var shift = 0; var ok = false;
              while (pos < b.length && shift < 64) {
                var by = b[pos++];
                v = v + (by & 127) * Math.pow(2, shift);
                shift += 7;
                if ((by & 128) === 0) { ok = true; break; }
              }
              if (!ok) return '';
              out.push('f' + num + ' varint=' + v);
            } else if (wire === 2) {
              var len = 0; var sh2 = 0; var ok2 = false;
              while (pos < b.length && sh2 < 32) {
                var by2 = b[pos++];
                len = len + (by2 & 127) * Math.pow(2, sh2);
                sh2 += 7;
                if ((by2 & 128) === 0) { ok2 = true; break; }
              }
              if (!ok2 || pos + len > b.length) return '';
              var slice = b.slice(pos, pos + len);
              var sub = '';
              if (len >= 4 && len <= 1024) { sub = mjrProtoSummary(slice.buffer); }
              out.push('f' + num + ' bytes ' + len + 'B' + (sub ? ' {' + sub + '}' : (len <= 16 ? ' hex=' + hexOf(slice.buffer) : '')));
              pos += len;
            } else if (wire === 5) {
              if (pos + 4 > b.length) return '';
              out.push('f' + num + ' fixed32');
              pos += 4;
            } else if (wire === 1) {
              if (pos + 8 > b.length) return '';
              out.push('f' + num + ' fixed64');
              pos += 8;
            } else { return ''; }
            fields++;
          }
          if (pos !== b.length || fields === 0) return '';
          return out.join('; ');
        } catch (e) { return ''; }
      }
      function mjrDoFetch(origArgs, url, method, headers, body, stk, replaceResp) {
        var args = origArgs;
        if (!args) {
          var init = { method: method || 'GET' };
          if (headers) init.headers = headers;
          if (body !== undefined && body !== null && body !== '') init.body = body;
          args = [url, init];
        }
        var dispBody = (typeof body === 'string') ? String(body).slice(0, 4000) : (body ? '[binary]' : '');
        var protoSum = '';
        try { if (body && typeof body !== 'string') protoSum = mjrProtoSummary(body); } catch (e9) {}
        var start = performance.now();
        return origFetch.apply(window, args).then(function(res) {
          var h = {};
          try { res.headers.forEach(function(v, k) { h[k] = v; }); } catch (e2) {}
          var mime = '';
          try { mime = res.headers.get('content-type') || ''; } catch (e3) {}
          var isM3U8 = String(url).indexOf('.m3u8') !== -1;
          var done = false;
          function send(status, b) {
            if (done) return; done = true;
            if (!on()) return;
            post({kind: 'forensic', type: 'request', method: method, url: String(url), status: status, duration: Math.round(performance.now() - start), reqHeaders: headers, reqBody: dispBody, challengeProto: protoSum, resHeaders: h, resBody: b || '', mime: mime, stack: stk, finalURL: (res.url || String(url)), redirected: !!res.redirected});
          }
          if (replaceResp !== undefined && replaceResp !== null) {
            send(res.status, String(replaceResp).slice(0, 20000));
            try { return new Response(replaceResp, { status: res.status, headers: { 'Content-Type': 'text/plain' } }); } catch (e9) { return res; }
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
          if (on()) post({kind: 'forensic', type: 'request', method: method, url: String(url), status: 0, duration: Math.round(performance.now() - start), reqHeaders: headers, reqBody: dispBody, challengeProto: protoSum, resHeaders: {}, resBody: '', mime: '', stack: stk, finalURL: String(url), redirected: false});
          throw err;
        });
      }
      window.fetch = function mjrForensicFetch() {
        if (!on()) return origFetch.apply(this, arguments);
        var url = '', method = 'GET', reqHeaders = {}, reqBody = '', origBody = '';
        try {
          var input = arguments[0];
          url = (typeof input === 'string') ? input : (input && input.url) || '';
          var opts = arguments[1] || {};
          method = opts.method || (input && input.method) || 'GET';
          reqHeaders = readHeaders(input, opts);
          origBody = opts.body || (input && input.body) || '';
          if (opts.body) reqBody = shortStr(opts.body, 4000);
          else if (input && input.body) { try { reqBody = shortStr(input.body, 4000); } catch (e0) {} }
        } catch (e) {}
        var stk = stackOf();
        var bpRule = findRule(url, method, 'breakpoint');
        if (bpRule) {
          return breakpointFetch(bpRule, url, method, reqHeaders, origBody, reqBody, stk).then(function(d) {
            return mjrDoFetch(null, d.url, method, d.headers, d.body, stk, null);
          });
        }
        var iRule = findRule(url, method, 'intercept');
        if (iRule) {
          var applied = applyInterceptRule(iRule, url, method, reqHeaders, origBody);
          if (applied.blocked) {
            post({kind: 'forensic', type: 'intercept', method: method, url: String(url), status: 403, message: 'Rule ' + iRule.name + ': diblokir', stack: stk});
            try { return Promise.resolve(new Response('', { status: 403, statusText: 'Blocked by MJR Browser' })); } catch (e8) { return Promise.reject(new Error('Blocked by MJR Browser intercept rule: ' + iRule.name)); }
          }
          if (applied.changed.length) {
            post({kind: 'forensic', type: 'intercept', method: method, url: String(applied.url), status: 0, message: 'Rule ' + iRule.name + ': ' + applied.changed.join(', '), stack: stk});
          }
          var rr = (iRule.action === 'replaceResponse') ? iRule.value : null;
          return mjrDoFetch(null, applied.url, method, applied.headers, applied.body, stk, rr);
        }
        return mjrDoFetch(arguments, url, method, reqHeaders, origBody, stk, null);
      };
      // ---- Ambil kunci AES-128 HLS (v1.0.100, item 7): dipanggil native
      // saat playlist AES-128 terdeteksi. Pakai fetch ASLI (bukan wrapper)
      // supaya tidak double-post; hasilnya dicatat sebagai event DRM.
      window.__mjrForensicsFetchAESKey = function(uri) {
        try {
          return origFetch(uri, { credentials: 'include' }).then(function(r) {
            return r.arrayBuffer();
          }).then(function(buf) {
            var hex = hexOf(buf);
            var b64 = b64Of(buf);
            post({kind: 'forensic', type: 'drm', url: String(uri), algo: 'aes128-key', message: 'Kunci AES-128 HLS dari ' + uri + ' (' + buf.byteLength + ' byte) — kunci segmen ini BISA dilihat (bukan CDM): hex ' + hex, hex: hex, key: b64});
            return hex;
          }).catch(function(e) {
            post({kind: 'forensic', type: 'drm', url: String(uri), algo: 'aes128-key', message: 'Gagal mengambil kunci AES-128 dari ' + uri + ': ' + (e && e.message ? e.message : e)});
            return '';
          });
        } catch (e) { return Promise.resolve(''); }
      };
      var origOpen = XMLHttpRequest.prototype.open;
      var origSend = XMLHttpRequest.prototype.send;
      var origSetHeader = XMLHttpRequest.prototype.setRequestHeader;
      XMLHttpRequest.prototype.setRequestHeader = function(k, v) {
        try { this.__mjrFReqHeaders = this.__mjrFReqHeaders || {}; this.__mjrFReqHeaders[k] = v; } catch (e) {}
        return origSetHeader.apply(this, arguments);
      };
      XMLHttpRequest.prototype.open = function(method, url) {
        this.__mjrFMethod = method; this.__mjrFURL = url;
        return origOpen.apply(this, arguments);
      };
      XMLHttpRequest.prototype.send = function mjrForensicSend(body) {
        var xhr = this;
        if (!on()) return origSend.apply(this, arguments);
        var stk = stackOf();
        var start = performance.now();
        var reqBody = '';
        try { reqBody = (typeof body === 'string') ? body.slice(0, 4000) : (body ? '[binary]' : ''); } catch (e) {}
        var protoSum = '';
        try { if (body && typeof body !== 'string') protoSum = mjrProtoSummary(body); } catch (e9) {}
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
          post({kind: 'forensic', type: 'request', method: xhr.__mjrFMethod || 'GET', url: String(xhr.__mjrFURL || ''), status: xhr.status || 0, duration: Math.round(performance.now() - start), reqHeaders: xhr.__mjrFReqHeaders || {}, reqBody: reqBody, challengeProto: protoSum, resHeaders: resHeaders, resBody: resBody, mime: mime, stack: stk, finalURL: (xhr.responseURL || String(xhr.__mjrFURL || '')), redirected: !!(xhr.responseURL && xhr.responseURL !== String(xhr.__mjrFURL || ''))});
        }
        xhr.addEventListener('load', done);
        xhr.addEventListener('error', done);
        var xbpRule = findRule(xhr.__mjrFURL || '', xhr.__mjrFMethod || 'GET', 'breakpoint');
        if (xbpRule) {
          var xbpId = 'bp' + (++bpSeq) + '_' + Date.now();
          bpPendingXHR[xbpId] = { xhr: xhr, body: body, start: start, stk: stk };
          post({kind: 'forensic', type: 'breakpoint', bpId: xbpId, method: xhr.__mjrFMethod || 'GET', url: String(xhr.__mjrFURL || ''), reqHeaders: xhr.__mjrFReqHeaders || {}, reqBody: reqBody, message: xbpRule.name, stack: stk});
          setTimeout(function() { resolveXHRBreakpoint(xbpId, 'continue', null, null, null); }, 60000);
          return;
        }
        var xiRule = findRule(xhr.__mjrFURL || '', xhr.__mjrFMethod || 'GET', 'intercept');
        if (xiRule) {
          var xapplied = applyInterceptRule(xiRule, xhr.__mjrFURL || '', xhr.__mjrFMethod || 'GET', xhr.__mjrFReqHeaders || {}, body);
          if (xapplied.blocked) {
            post({kind: 'forensic', type: 'intercept', method: xhr.__mjrFMethod || 'GET', url: String(xhr.__mjrFURL || ''), status: 403, message: 'Rule ' + xiRule.name + ': diblokir', stack: stk});
            try { xhr.dispatchEvent(new Event('error')); } catch (e5) {}
            return;
          }
          if (xapplied.changed.length) {
            post({kind: 'forensic', type: 'intercept', method: xhr.__mjrFMethod || 'GET', url: String(xapplied.url), status: 0, message: 'Rule ' + xiRule.name + ': ' + xapplied.changed.join(', '), stack: stk});
          }
          if (xapplied.url !== (xhr.__mjrFURL || '')) {
            try { origOpen.call(xhr, xhr.__mjrFMethod || 'GET', xapplied.url); xhr.__mjrFURL = xapplied.url; } catch (e6) {}
          }
          if (xapplied.changedHeader) {
            try { origSetHeader.call(xhr, xapplied.changedHeader.name, xapplied.changedHeader.value); xhr.__mjrFReqHeaders = xapplied.headers; } catch (e7) {}
          }
          return origSend.call(xhr, xapplied.body);
        }
        return origSend.apply(this, arguments);
      };
      function hookSubtle() {
        try {
          var subtle = window.crypto && window.crypto.subtle;
          if (!subtle || subtle.__mjrFHooked) return;
          subtle.__mjrFHooked = true;
          var origSign = subtle.sign.bind(subtle);
          subtle.sign = function mjrForensicSign(algo, key, data) {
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
          subtle.importKey = function mjrForensicImport(format, keyData, algo, extractable, usages) {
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
          subtle.digest = function mjrForensicDigest(algo, data) {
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
      window.__mjrForensicsWatchCryptoJS = function() {
        var tries = 0;
        var timer = setInterval(function() {
          tries += 1;
          if (tries > 30) { clearInterval(timer); return; }
          try {
            var CJ = window.CryptoJS;
            if (!CJ || CJ.__mjrFHooked) return;
            CJ.__mjrFHooked = true;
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
          if (!OrigWS || OrigWS.__mjrFHooked) return;
          OrigWS.__mjrFHooked = true;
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
      // ---- DOM & scripts: snapshot on record start + live mutations ----
      function domSnapshot() {
        try {
          var res = [];
          if (window.performance && performance.getEntriesByType) {
            var entries = performance.getEntriesByType('resource');
            for (var k = 0; k < entries.length && res.length < 60; k++) {
              var e = entries[k];
              if (e.initiatorType === 'script' || e.initiatorType === 'iframe' || e.initiatorType === 'link') {
                res.push(e.initiatorType + ' ' + e.name);
              }
            }
          }
          var scripts = document.querySelectorAll('script[src]');
          for (var s = 0; s < scripts.length && res.length < 80; s++) res.push('script ' + scripts[s].src);
          var frames = document.querySelectorAll('iframe[src]');
          for (var f = 0; f < frames.length && res.length < 80; f++) res.push('iframe ' + frames[f].src);
          if (res.length) post({kind: 'forensic', type: 'dom', url: location.href, message: res.join(String.fromCharCode(10)), stack: ''});
        } catch (e) {}
      }
      window.__mjrForensicsDomSnapshot = domSnapshot;
      function describeNode(n) {
        try {
          var d = n.tagName ? n.tagName.toLowerCase() : '#text';
          if (n.id) d += '#' + n.id;
          if (n.className && typeof n.className === 'string') {
            var clsParts = n.className.trim().split(' ');
            var cls = [];
            for (var ci = 0; ci < clsParts.length && cls.length < 2; ci++) { if (clsParts[ci]) cls.push(clsParts[ci]); }
            if (cls.length) d += '.' + cls.join('.');
          }
          if (n.src) d += ' src=' + String(n.src).slice(0, 120);
          return d;
        } catch (e) { return '?'; }
      }
      var domCount = 0;
      var domTimer = null;
      var domPending = [];
      function hookDom() {
        try {
          if (!window.MutationObserver) return;
          var obs = new MutationObserver(function(muts) {
            if (!on() || domCount >= 100) return;
            for (var m = 0; m < muts.length; m++) {
              var added = muts[m].addedNodes;
              for (var a = 0; a < added.length; a++) {
                var node = added[a];
                if (node.nodeType !== 1) continue;
                domPending.push('+' + describeNode(node));
                if (node.tagName === 'SCRIPT' && node.src) domPending.push('+script ' + node.src);
                if (node.tagName === 'IFRAME' && node.src) domPending.push('+iframe ' + node.src);
              }
            }
            if (domPending.length && !domTimer) {
              domTimer = setTimeout(function() {
                domTimer = null;
                if (!on() || !domPending.length) { domPending = []; return; }
                var batch = domPending.splice(0, 20);
                domCount += batch.length;
                post({kind: 'forensic', type: 'dom', url: location.href, message: batch.join(String.fromCharCode(10)), stack: ''});
              }, 500);
            }
          });
          obs.observe(document.documentElement, { childList: true, subtree: true });
        } catch (e) {}
      }
      // ---- fingerprinting detection ----
      function trackApi(name) {
        if (on()) post({kind: 'forensic', type: 'track', url: location.href, message: name, stack: stackOf()});
      }
      function hookTracking() {
        try {
          var cvs = HTMLCanvasElement.prototype;
          if (cvs.toDataURL && !cvs.toDataURL.__mjrFHooked) {
            var origToDataURL = cvs.toDataURL;
            cvs.toDataURL = function() { trackApi('canvas.toDataURL'); return origToDataURL.apply(this, arguments); };
            cvs.toDataURL.__mjrFHooked = true;
          }
          if (cvs.toBlob && !cvs.toBlob.__mjrFHooked) {
            var origToBlob = cvs.toBlob;
            cvs.toBlob = function() { trackApi('canvas.toBlob'); return origToBlob.apply(this, arguments); };
            cvs.toBlob.__mjrFHooked = true;
          }
          var ctx2d = CanvasRenderingContext2D.prototype;
          if (ctx2d && ctx2d.getImageData && !ctx2d.getImageData.__mjrFHooked) {
            var origGetImageData = ctx2d.getImageData;
            ctx2d.getImageData = function() { trackApi('canvas.getImageData'); return origGetImageData.apply(this, arguments); };
            ctx2d.getImageData.__mjrFHooked = true;
          }
          var glProto = null;
          try { var t = document.createElement('canvas').getContext('webgl'); if (t) glProto = Object.getPrototypeOf(t); } catch (e) {}
          if (glProto && glProto.getParameter && !glProto.getParameter.__mjrFHooked) {
            var origGetParameter = glProto.getParameter;
            glProto.getParameter = function(p) {
              // v1.2.52 (R2-4): catat pname-nya saja, bukan nilai baliknya.
              try { trackApi('webgl.getParameter(' + p + ')'); } catch (e) {}
              return origGetParameter.apply(this, arguments);
            };
            glProto.getParameter.__mjrFHooked = true;
          }
          if (glProto && glProto.readPixels && !glProto.readPixels.__mjrFHooked) {
            var origReadPixels = glProto.readPixels;
            glProto.readPixels = function() { trackApi('webgl.readPixels'); return origReadPixels.apply(this, arguments); };
            glProto.readPixels.__mjrFHooked = true;
          }
          if (navigator.getBattery && !navigator.getBattery.__mjrFHooked) {
            var origBattery = navigator.getBattery.bind(navigator);
            navigator.getBattery = function() { trackApi('navigator.getBattery'); return origBattery(); };
            navigator.getBattery.__mjrFHooked = true;
          }
          if (document.fonts && document.fonts.check && !document.fonts.check.__mjrFHooked) {
            var origCheck = document.fonts.check.bind(document.fonts);
            document.fonts.check = function() { trackApi('document.fonts.check'); return origCheck.apply(this, arguments); };
            document.fonts.check.__mjrFHooked = true;
          }
          try {
            var acProto = window.AudioContext && window.AudioContext.prototype;
            if (acProto && acProto.createAnalyser && !acProto.createAnalyser.__mjrFHooked) {
              var origAnalyser = acProto.createAnalyser;
              acProto.createAnalyser = function() { trackApi('AudioContext.createAnalyser'); return origAnalyser.apply(this, arguments); };
              acProto.createAnalyser.__mjrFHooked = true;
            }
          } catch (e) {}
          // v1.2.52 (R2-4): getter data AnalyserNode — panggilan saja,
          // tanpa data audio apa pun.
          try {
            var anProto = window.AnalyserNode && window.AnalyserNode.prototype;
            if (anProto) {
              if (anProto.getByteFrequencyData && !anProto.getByteFrequencyData.__mjrFHooked) {
                var origBFD = anProto.getByteFrequencyData;
                anProto.getByteFrequencyData = function() { trackApi('AnalyserNode.getByteFrequencyData'); return origBFD.apply(this, arguments); };
                anProto.getByteFrequencyData.__mjrFHooked = true;
              }
              if (anProto.getFloatFrequencyData && !anProto.getFloatFrequencyData.__mjrFHooked) {
                var origFFD = anProto.getFloatFrequencyData;
                anProto.getFloatFrequencyData = function() { trackApi('AnalyserNode.getFloatFrequencyData'); return origFFD.apply(this, arguments); };
                anProto.getFloatFrequencyData.__mjrFHooked = true;
              }
            }
          } catch (e) {}
        } catch (e) {}
      }
      // ---- sendBeacon + EventSource ----
      function hookBeaconSSE() {
        try {
          if (navigator.sendBeacon && !navigator.sendBeacon.__mjrFHooked) {
            var origBeacon = navigator.sendBeacon.bind(navigator);
            navigator.sendBeacon = function(url, data) {
              if (on()) {
                var text = '';
                try { text = (typeof data === 'string') ? data : (data ? '[binary ' + (data.byteLength || data.size || '?') + ' B]' : ''); } catch (e) { text = ''; }
                post({kind: 'forensic', type: 'request', method: 'BEACON', url: String(url), reqBody: String(text).slice(0, 4000), resBody: '', stack: stackOf()});
              }
              return origBeacon(url, data);
            };
            navigator.sendBeacon.__mjrFHooked = true;
          }
          var OrigES = window.EventSource;
          if (OrigES && !OrigES.__mjrFHooked) {
            OrigES.__mjrFHooked = true;
            window.EventSource = function(url, opts) {
              var es = opts === undefined ? new OrigES(url) : new OrigES(url, opts);
              var esUrl = String(url);
              try {
                es.addEventListener('message', function(e) {
                  if (!on()) return;
                  post({kind: 'forensic', type: 'sse', direction: 'in', url: esUrl, message: String(e.data).slice(0, 4000), stack: ''});
                });
              } catch (e) {}
              return es;
            };
            window.EventSource.prototype = OrigES.prototype;
          }
        } catch (e) {}
      }
      // ---- eval & WASM detection (v1.0.98): installed lazily when
      // recording starts (direct eval keeps its local scope until then),
      // restored when recording stops.
      var origEvalFn = null, origFunctionCtor = null;
      var origWasmInstantiate = null, origWasmInstantiateStreaming = null, origWasmCompile = null, origWasmCompileStreaming = null;
      var origSetTimeout = null, origSetInterval = null;
      function wasmSize(b) {
        try {
          if (!b) return '';
          if (b.byteLength !== undefined) return b.byteLength + ' B';
          return '';
        } catch (e) { return ''; }
      }
      function wasmListExports(p, label) {
        try {
          if (p && p.then) p.then(function(r) {
            if (!on()) return;
            try {
              var mod = (r && r.module) ? r.module : r;
              var ex = [], im = [];
              if (window.WebAssembly && WebAssembly.Module) {
                if (WebAssembly.Module.exports) { var e2 = WebAssembly.Module.exports(mod) || []; for (var i = 0; i < e2.length; i++) { ex.push((e2[i].kind || '') + ' ' + (e2[i].name || '')); } }
                if (WebAssembly.Module.imports) { var i2 = WebAssembly.Module.imports(mod) || []; for (var j = 0; j < i2.length; j++) { im.push((i2[j].module || '') + '.' + (i2[j].name || '') + ' (' + (i2[j].kind || '') + ')'); } }
              }
              post({kind: 'forensic', type: 'wasm', url: location.href, message: label + ' exports: ' + ex.slice(0, 20).join(', ') + ' | imports: ' + im.slice(0, 20).join(', '), stack: ''});
            } catch (e) {}
          });
        } catch (e3) {}
      }
      // ---- DRM / Encrypted Media (v1.0.100): catat kalau halaman memakai
      // Widevine / FairPlay / PlayReady / ClearKey. Yang tercatat: sistem
      // DRM-nya, konfigurasi yang diminta (codec + robustness L1/L3),
      // apakah akses diberikan, initData yang DIURAI (pssh -> system ID +
      // KID terbaca, keyids JSON, sinf FairPlay), permintaan lisensi +
      // request server lisensi yang tertaut, status kunci, dan HDCP.
      // Kunci konten TIDAK PERNAH terlihat — kunci itu hidup di dalam CDM
      // (black box) dan respons lisensi hanya diteruskan ke CDM, bukan
      // dibaca. PENGECUALIAN: ClearKey — lisensinya JSON berisi kunci,
      // jadi kunci + KID-nya memang bisa dicatat.
      var drmSessionSeq = 0;
      function drmName(ks) {
        if (!ks) return '';
        if (ks.indexOf('widevine') !== -1) return 'Widevine';
        if (ks.indexOf('fps') !== -1) return 'FairPlay';
        if (ks.indexOf('playready') !== -1) return 'PlayReady';
        if (ks.indexOf('clearkey') !== -1) return 'ClearKey';
        return ks;
      }
      function drmRobustLabel(r) {
        if (!r) return '';
        if (r === 'HW_SECURE_ALL' || r === 'HW_SECURE_CRYPTO' || r === 'HW_SECURE_DECODE') return r + ' (L1 hardware)';
        if (r === 'SW_SECURE_CRYPTO' || r === 'SW_SECURE_DECODE') return r + ' (L3 software)';
        return r;
      }
      function drmCfgSummary(cfgs) {
        try {
          if (!cfgs || !cfgs.length) return '';
          var c = cfgs[0];
          var parts = [];
          if (c.videoCapabilities && c.videoCapabilities.length) {
            var v = c.videoCapabilities[0];
            parts.push('video ' + (v.contentType || ''));
            if (v.robustness) parts.push('robustness ' + drmRobustLabel(v.robustness));
          }
          if (c.audioCapabilities && c.audioCapabilities.length) {
            var a = c.audioCapabilities[0];
            parts.push('audio ' + (a.contentType || ''));
            if (a.robustness) parts.push('robustness audio ' + drmRobustLabel(a.robustness));
          }
          if (c.sessionTypes) parts.push('sesi ' + c.sessionTypes.join(', '));
          if (c.persistentState) parts.push('persistent ' + c.persistentState);
          return parts.join(' · ');
        } catch (e) { return ''; }
      }
      function uuidOf(b, off) {
        try {
          var h = '';
          for (var i = 0; i < 16; i++) { var x = b[off + i].toString(16); h += (x.length === 1 ? '0' + x : x); }
          return h.slice(0, 8) + '-' + h.slice(8, 12) + '-' + h.slice(12, 16) + '-' + h.slice(16, 20) + '-' + h.slice(20, 32);
        } catch (e) { return ''; }
      }
      function drmSystemFromUUID(uuid) {
        if (uuid === 'edef8ba9-79d6-4ace-a3c8-27dcd51d21ed') return 'Widevine';
        if (uuid === '9a04f079-9840-4286-ab92-e65be0885f95') return 'PlayReady';
        if (uuid === '1077efec-c0b2-4d02-ace3-3c1e52e2fb4b') return 'Common (cenc)';
        if (uuid === 'f239e769-efa3-4850-9c16-a903c6932efb') return 'Adobe Primetime';
        return uuid;
      }
      // Urai initData jadi {system, kids[], note}. Tangani: pssh box
      // (cenc), JSON {"kids":[...]} (keyids / ClearKey), sinf (FairPlay
      // lama), dan 16 byte mentah (webm KID).
      function parseInitData(initDataType, initData) {
        var out = { system: '', kids: [], note: '' };
        try {
          if (!initData) return out;
          var b = new Uint8Array(initData);
          if (initDataType === 'keyids') {
            var txt = '';
            try { txt = new TextDecoder().decode(b); } catch (e) {}
            var obj = JSON.parse(txt);
            if (obj && obj.kids) { for (var i = 0; i < obj.kids.length; i++) out.kids.push(String(obj.kids[i])); }
            out.note = 'keyids JSON (' + out.kids.length + ' KID)';
            return out;
          }
          if (initDataType === 'sinf' || initDataType === 'fairplay') {
            out.system = 'FairPlay';
            out.note = 'sinf (FairPlay) — key URI ada di dalam box, lihat hex';
            return out;
          }
          if (b.length === 16 && (initDataType === 'webm' || initDataType === 'cenc')) {
            out.kids.push(uuidOf(b, 0));
            out.note = 'KID mentah 16 byte';
            return out;
          }
          if (b.length >= 32) {
            var tag = String.fromCharCode(b[4], b[5], b[6], b[7]);
            if (tag === 'pssh') {
              var ver = b[8];
              var sys = uuidOf(b, 12);
              out.system = drmSystemFromUUID(sys);
              var off = 28;
              if (ver >= 1) {
                var count = (b[off] << 24) | (b[off + 1] << 16) | (b[off + 2] << 8) | b[off + 3];
                off += 4;
                for (var k = 0; k < count && off + 16 <= b.length; k++) { out.kids.push(uuidOf(b, off)); off += 16; }
              }
              out.note = 'pssh v' + ver + ' · ' + out.system + ' · ' + out.kids.length + ' KID';
              return out;
            }
          }
          out.note = 'initData ' + b.length + ' byte (format tidak dikenali, lihat hex)';
        } catch (e) {}
        return out;
      }
      function hookEME() {
        try {
          if (window.__mjrFEMEHooked) return;
          window.__mjrFEMEHooked = true;
          if (navigator && typeof navigator.requestMediaKeySystemAccess === 'function') {
            var origRMSA = navigator.requestMediaKeySystemAccess.bind(navigator);
            navigator.requestMediaKeySystemAccess = function(ks, cfgs) {
              if (window.__mjrDRMProbe) { return origRMSA(ks, cfgs); }
              var short = drmName(ks);
              var cfg = drmCfgSummary(cfgs);
              var p;
              try { p = origRMSA(ks, cfgs); } catch (e) {
                if (on()) post({kind: 'forensic', type: 'drm', url: location.href, message: short + ' · requestMediaKeySystemAccess · DITOLAK sinkron' + (cfg ? ' (' + cfg + ')' : ''), key: ks, algo: 'keysystem', stack: stackOf()});
                throw e;
              }
              if (p && typeof p.then === 'function') {
                p.then(function(access) {
                  if (on()) post({kind: 'forensic', type: 'drm', url: location.href, message: short + ' · requestMediaKeySystemAccess · akses DIBERIKAN' + (cfg ? ' (' + cfg + ')' : ''), key: ks, algo: 'keysystem', stack: stackOf()});
                  try {
                    if (access && access.createMediaKeys) {
                      var origCMK = access.createMediaKeys.bind(access);
                      access.createMediaKeys = function() {
                        var mp = origCMK();
                        if (mp && typeof mp.then === 'function') { mp.then(function(mk) { try { mk.__mjrKeySystem = ks; } catch (e2) {} }); }
                        return mp;
                      };
                    }
                  } catch (e3) {}
                }, function(err) {
                  if (on()) post({kind: 'forensic', type: 'drm', url: location.href, message: short + ' · requestMediaKeySystemAccess · akses DITOLAK (' + (err && err.name ? err.name : 'error') + ')' + (cfg ? ' · ' + cfg : ''), key: ks, algo: 'keysystem', stack: stackOf()});
                });
              }
              return p;
            };
          }
          if (window.MediaKeys && MediaKeys.prototype) {
            if (MediaKeys.prototype.createSession) {
              var origCreateSession = MediaKeys.prototype.createSession;
              MediaKeys.prototype.createSession = function() {
                var sess = origCreateSession.apply(this, arguments);
                try {
                  var ks = this.__mjrKeySystem || '';
                  drmSessionSeq += 1;
                  var sid = 's' + drmSessionSeq;
                  try { sess.__mjrKeySystem = ks; sess.__mjrSessionId = sid; } catch (e) {}
                  sess.addEventListener('message', function(ev) {
                    if (!on()) return;
                    var hx = '';
                    try { hx = hexOf(ev.message).slice(0, 8192); } catch (e2) {}
                    post({kind: 'forensic', type: 'drm', url: location.href, message: drmName(ks) + ' · permintaan lisensi (' + (ev.messageType || '?') + ') · ' + (ev.message ? ev.message.byteLength : 0) + ' byte — URL server lisensi ada di request fetch/XHR setelah event ini', key: ks, algo: 'license', hex: hx, session: sid, stack: stackOf()});
                  });
                  sess.addEventListener('keystatuseschange', function() {
                    if (!on()) return;
                    var parts = [];
                    try {
                      sess.keyStatuses.forEach(function(status, keyId) {
                        var k = '';
                        try { k = hexOf(keyId).slice(0, 16); } catch (e2) {}
                        parts.push(status + (k ? ':' + k : ''));
                      });
                    } catch (e2) {}
                    post({kind: 'forensic', type: 'drm', url: location.href, message: drmName(ks) + ' · status kunci: ' + (parts.join(', ') || 'tidak ada'), key: ks, algo: 'keystatus', session: sid, stack: stackOf()});
                  });
                } catch (e2) {}
                return sess;
              };
            }
            if (MediaKeys.prototype.getStatusForPolicy) {
              var origGSP = MediaKeys.prototype.getStatusForPolicy;
              MediaKeys.prototype.getStatusForPolicy = function(policy) {
                var ks = this.__mjrKeySystem || '';
                var p = origGSP.apply(this, arguments);
                if (p && typeof p.then === 'function') {
                  p.then(function(status) {
                    if (on()) post({kind: 'forensic', type: 'drm', url: location.href, message: drmName(ks) + ' · HDCP policy ' + JSON.stringify(policy) + ' -> ' + status, key: ks, algo: 'hdcp', stack: stackOf()});
                  });
                }
                return p;
              };
            }
          }
          if (window.MediaKeySession && MediaKeySession.prototype) {
            if (MediaKeySession.prototype.generateRequest) {
              var origGenReq = MediaKeySession.prototype.generateRequest;
              MediaKeySession.prototype.generateRequest = function(initDataType, initData) {
                if (on()) {
                  var ks = this.__mjrKeySystem || '';
                  var sid = this.__mjrSessionId || '';
                  var hx = '';
                  try { hx = hexOf(initData).slice(0, 8192); } catch (e) {}
                  var parsed = parseInitData(initDataType, initData);
                  var sys = parsed.system || drmName(ks);
                  var kidTxt = parsed.kids.length ? ' · KID ' + parsed.kids.join(', ') : '';
                  post({kind: 'forensic', type: 'drm', url: location.href, message: sys + ' · generateRequest · initDataType ' + initDataType + ' · ' + (initData ? initData.byteLength : 0) + ' byte (' + parsed.note + ')' + kidTxt, key: ks, algo: initDataType || '', hex: hx, kids: parsed.kids, system: sys, session: sid, stack: stackOf()});
                }
                return origGenReq.apply(this, arguments);
              };
            }
            if (MediaKeySession.prototype.update) {
              var origUpdate = MediaKeySession.prototype.update;
              MediaKeySession.prototype.update = function(response) {
                if (on()) {
                  var ks = this.__mjrKeySystem || '';
                  var sid = this.__mjrSessionId || '';
                  post({kind: 'forensic', type: 'drm', url: location.href, message: drmName(ks) + ' · update · respons lisensi ' + (response ? response.byteLength : 0) + ' byte diteruskan ke CDM (kunci konten tetap di dalam CDM, tidak terlihat)', key: ks, algo: 'license-response', session: sid, hex: hexOf(response ? response.slice(0, 32) : new ArrayBuffer(0)), stack: stackOf()});
                  if (ks && ks.indexOf('clearkey') !== -1) {
                    try {
                      var txt = new TextDecoder().decode(new Uint8Array(response));
                      var obj = JSON.parse(txt);
                      if (obj && obj.keys) {
                        for (var i = 0; i < obj.keys.length; i++) {
                          var kk = obj.keys[i];
                          post({kind: 'forensic', type: 'drm', url: location.href, message: 'ClearKey · KID ' + (kk.kid || '?') + ' · kunci (base64url) ' + (kk.k || '?') + ' — kunci ini memang dikirim sebagai JSON, jadi bisa dicatat', key: ks, algo: 'clearkey-key', hex: (kk.k || ''), kids: [kk.kid || ''], session: sid, stack: stackOf()});
                        }
                      }
                    } catch (e2) {}
                  }
                }
                return origUpdate.apply(this, arguments);
              };
            }
          }
          if (window.HTMLMediaElement && HTMLMediaElement.prototype) {
            if (HTMLMediaElement.prototype.setMediaKeys) {
              var origSMK = HTMLMediaElement.prototype.setMediaKeys;
              HTMLMediaElement.prototype.setMediaKeys = function(mk) {
                var ks = (mk && mk.__mjrKeySystem) || '';
                if (on()) post({kind: 'forensic', type: 'drm', url: location.href, message: 'setMediaKeys' + (ks ? ' · ' + drmName(ks) : '') + ' · video ' + (this.currentSrc || this.src || '(belum ada src)'), key: ks, algo: 'setMediaKeys', stack: stackOf()});
                return origSMK.apply(this, arguments);
              };
            }
            if (HTMLMediaElement.prototype.webkitSetMediaKeys) {
              var origWSMK = HTMLMediaElement.prototype.webkitSetMediaKeys;
              HTMLMediaElement.prototype.webkitSetMediaKeys = function(keys) {
                if (on()) post({kind: 'forensic', type: 'drm', url: location.href, message: 'webkitSetMediaKeys (FairPlay legacy) · video ' + (this.currentSrc || this.src || '(belum ada src)'), key: 'com.apple.fps', algo: 'webkitSetMediaKeys', stack: stackOf()});
                return origWSMK.apply(this, arguments);
              };
            }
            if (HTMLMediaElement.prototype.addEventListener) {
              var origAEL = HTMLMediaElement.prototype.addEventListener;
              HTMLMediaElement.prototype.addEventListener = function(type, listener, opts) {
                if ((type === 'webkitneedkey' || type === 'needkey') && typeof listener === 'function') {
                  var wrapped = function(ev) {
                    if (on()) {
                      var hx = '';
                      try { hx = hexOf(ev.initData).slice(0, 8192); } catch (e) {}
                      post({kind: 'forensic', type: 'drm', url: location.href, message: 'needkey (FairPlay legacy) · initData ' + (ev.initData ? ev.initData.byteLength : 0) + ' byte', key: 'com.apple.fps', algo: 'needkey', hex: hx, stack: stackOf()});
                    }
                    return listener.apply(this, arguments);
                  };
                  return origAEL.call(this, type, wrapped, opts);
                }
                return origAEL.apply(this, arguments);
              };
            }
          }
          // Pindai DRM sekali tap (dipanggil dari native, BUKAN saat merekam):
          // daftar semua <video>/<audio> + status MediaKeys-nya, dan probe
          // dukungan 4 sistem DRM di perangkat ini. Probe-nya ditekan
          // posting-nya lewat __mjrDRMProbe supaya tidak mengotori rekaman.
          window.__mjrForensicsScanDRM = function() {
            return (async function() {
              var videos = [];
              try {
                var els = document.querySelectorAll('video, audio');
                for (var i = 0; i < els.length; i++) {
                  var el = els[i];
                  var ks = '';
                  try { if (el.mediaKeys && el.mediaKeys.__mjrKeySystem) ks = el.mediaKeys.__mjrKeySystem; } catch (e) {}
                  videos.push({ src: el.currentSrc || el.src || '', hasMediaKeys: !!(el.mediaKeys), keySystem: ks });
                }
              } catch (e) {}
              var support = {};
              var tests = [
                ['widevine', 'com.widevine.alpha'],
                ['fairplay', 'com.apple.fps'],
                ['playready', 'com.microsoft.playready'],
                ['clearkey', 'org.w3.clearkey']
              ];
              try {
                window.__mjrDRMProbe = true;
                for (var t = 0; t < tests.length; t++) {
                  var ok = false;
                  try {
                    if (navigator && typeof navigator.requestMediaKeySystemAccess === 'function') {
                      await navigator.requestMediaKeySystemAccess(tests[t][1], [{ initDataTypes: ['cenc'], videoCapabilities: [{ contentType: 'video/mp4;codecs="avc1.42E01E"' }] }]);
                      ok = true;
                    }
                  } catch (e2) { ok = false; }
                  support[tests[t][0]] = ok;
                }
              } catch (e3) {}
              try { window.__mjrDRMProbe = false; } catch (e4) {}
              return JSON.stringify({ videos: videos, support: support });
            })();
          };
        } catch (e) {}
      }
      function collapseWS(s) {
        var out = '';
        var lastSpace = false;
        for (var i = 0; i < s.length; i++) {
          var c = s.charAt(i);
          var sp = (c === ' ' || c === String.fromCharCode(10) || c === String.fromCharCode(13) || c === String.fromCharCode(9));
          if (sp) { if (!lastSpace) out += ' '; lastSpace = true; } else { out += c; lastSpace = false; }
        }
        return out;
      }
      // ---- Pindai konfigurasi EME di skrip halaman (v1.0.100, item 10):
      // ketahuan situs pakai DRM bahkan sebelum video diputar. Hanya skrip
      // inline + HTML halaman (skrip eksternal tidak diunduh di sini).
      window.__mjrForensicsScanEME = function() {
        try {
          var found = [];
          var keys = ['requestMediaKeySystemAccess', 'com.widevine.alpha', 'com.apple.fps', 'com.microsoft.playready', 'org.w3.clearkey', 'createMediaKeys', 'generateRequest', 'setMediaKeys', 'skd://'];
          var scripts = document.querySelectorAll('script');
          for (var s = 0; s < scripts.length; s++) {
            var txt = scripts[s].textContent || '';
            if (!txt) continue;
            for (var k = 0; k < keys.length; k++) {
              var idx = txt.indexOf(keys[k]);
              if (idx !== -1) {
                found.push({ system: keys[k], source: 'script inline #' + (s + 1), snippet: collapseWS(txt.slice(Math.max(0, idx - 60), idx + 120)) });
                break;
              }
            }
            if (found.length >= 10) break;
          }
          if (found.length < 10) {
            var html = document.documentElement ? (document.documentElement.outerHTML || '') : '';
            for (var k2 = 0; k2 < keys.length; k2++) {
              var idx2 = html.indexOf(keys[k2]);
              if (idx2 !== -1) {
                found.push({ system: keys[k2], source: 'HTML halaman', snippet: collapseWS(html.slice(Math.max(0, idx2 - 60), idx2 + 120)) });
                break;
              }
            }
          }
          return JSON.stringify({ found: found });
        } catch (e) { return JSON.stringify({ found: [] }); }
      };
      // ---- Nilai sidik jari mentah (v1.0.100, item 41): hash canvas,
      // renderer WebGL asli, font yang terdeteksi, dan info perangkat.
      // Dipanggil on-demand dari app (bukan otomatis) supaya tidak
      // mengganggu halaman.
      window.__mjrForensicsFingerprint = function() {
        try {
          var out = {};
          out.userAgent = navigator.userAgent || '';
          out.language = navigator.language || '';
          out.languages = (navigator.languages || []).join(',');
          out.platform = navigator.platform || '';
          out.screen = (screen.width || 0) + 'x' + (screen.height || 0) + 'x' + (screen.colorDepth || 0);
          out.timezone = '';
          try { out.timezone = Intl.DateTimeFormat().resolvedOptions().timeZone || ''; } catch (e) {}
          out.timezoneOffset = new Date().getTimezoneOffset();
          try { out.hardwareConcurrency = navigator.hardwareConcurrency || 0; } catch (e2) { out.hardwareConcurrency = 0; }
          try { out.deviceMemory = navigator.deviceMemory || 0; } catch (e3) { out.deviceMemory = 0; }
          try {
            var c = document.createElement('canvas');
            var x = c.getContext('2d');
            x.textBaseline = 'top';
            x.font = '14px Arial';
            x.fillText('MjrFingerprint123', 2, 2);
            x.fillStyle = 'rgba(102, 204, 0, 0.7)';
            x.fillText('MjrFingerprint123', 4, 4);
            var data = c.toDataURL();
            var h = 5381;
            for (var i = 0; i < data.length; i++) { h = ((h * 33) + data.charCodeAt(i)) >>> 0; }
            out.canvasHash = ('0000000' + h.toString(16)).slice(-8);
            out.canvasSample = data.slice(0, 80);
          } catch (e4) { out.canvasHash = ''; out.canvasSample = ''; }
          try {
            var glc = document.createElement('canvas');
            var gl = glc.getContext('webgl') || glc.getContext('experimental-webgl');
            if (gl) {
              var ext = gl.getExtension('WEBGL_debug_renderer_info');
              if (ext) {
                out.webglRenderer = gl.getParameter(ext.UNMASKED_RENDERER_WEBGL) || '';
                out.webglVendor = gl.getParameter(ext.UNMASKED_VENDOR_WEBGL) || '';
              } else {
                out.webglRenderer = gl.getParameter(gl.RENDERER) || '';
                out.webglVendor = gl.getParameter(gl.VENDOR) || '';
              }
            } else { out.webglRenderer = ''; out.webglVendor = ''; }
          } catch (e5) { out.webglRenderer = ''; out.webglVendor = ''; }
          out.fonts = '';
          if (document.body) {
            try {
              var probe = ['Arial', 'Verdana', 'Times New Roman', 'Courier New', 'Georgia', 'Palatino', 'Garamond', 'Comic Sans MS', 'Trebuchet MS', 'Arial Black', 'Impact', 'Helvetica', 'Monaco', 'Consolas', 'Menlo', 'Tahoma', 'Segoe UI', 'Roboto', 'Open Sans', 'Lato'];
              var base = document.createElement('span');
              base.style.fontFamily = 'monospace';
              base.textContent = 'mmmmmmmmmmlli';
              base.style.fontSize = '72px';
              document.body.appendChild(base);
              var baseW = base.offsetWidth;
              var found = [];
              for (var j = 0; j < probe.length; j++) {
                base.style.fontFamily = probe[j] + ', monospace';
                if (base.offsetWidth !== baseW) found.push(probe[j]);
              }
              document.body.removeChild(base);
              out.fonts = found.join(', ');
            } catch (e6) { out.fonts = ''; }
          }
          return JSON.stringify(out);
        } catch (e7) { return '{"error":"gagal"}'; }
      };
      function hookEvalWasm() {
        try {
          if (window.__mjrFEvalHooked) return;
          window.__mjrFEvalHooked = true;
          origEvalFn = window.eval;
          window.eval = function(code) {
            if (on()) post({kind: 'forensic', type: 'eval', url: location.href, message: String(code).slice(0, 500), stack: stackOf()});
            return origEvalFn(code);
          };
          origFunctionCtor = window.Function;
          window.Function = function() {
            if (on()) {
              var parts = [];
              for (var a = 0; a < arguments.length; a++) { try { parts.push(String(arguments[a]).slice(0, 200)); } catch (e) { parts.push('[?]'); } }
              post({kind: 'forensic', type: 'eval', url: location.href, message: 'new Function(' + parts.join(', ') + ')', stack: stackOf()});
            }
            return origFunctionCtor.apply(this, arguments);
          };
          window.Function.prototype = origFunctionCtor.prototype;
          if (window.WebAssembly) {
            if (WebAssembly.instantiate) {
              origWasmInstantiate = WebAssembly.instantiate;
              WebAssembly.instantiate = function(bytes, imports) {
                if (on()) post({kind: 'forensic', type: 'wasm', url: location.href, message: 'WebAssembly.instantiate ' + wasmSize(bytes), stack: stackOf()});
                var p = origWasmInstantiate.apply(WebAssembly, arguments);
                wasmListExports(p, 'WebAssembly.instantiate');
                return p;
              };
            }
            if (WebAssembly.instantiateStreaming) {
              origWasmInstantiateStreaming = WebAssembly.instantiateStreaming;
              WebAssembly.instantiateStreaming = function(source, imports) {
                if (on()) post({kind: 'forensic', type: 'wasm', url: location.href, message: 'WebAssembly.instantiateStreaming', stack: stackOf()});
                var p = origWasmInstantiateStreaming.apply(WebAssembly, arguments);
                wasmListExports(p, 'WebAssembly.instantiateStreaming');
                return p;
              };
            }
            if (WebAssembly.compile) {
              origWasmCompile = WebAssembly.compile;
              WebAssembly.compile = function(bytes) {
                if (on()) post({kind: 'forensic', type: 'wasm', url: location.href, message: 'WebAssembly.compile ' + wasmSize(bytes), stack: stackOf()});
                var p = origWasmCompile.apply(WebAssembly, arguments);
                wasmListExports(p, 'WebAssembly.compile');
                return p;
              };
            }
            if (WebAssembly.compileStreaming) {
              origWasmCompileStreaming = WebAssembly.compileStreaming;
              WebAssembly.compileStreaming = function(source) {
                if (on()) post({kind: 'forensic', type: 'wasm', url: location.href, message: 'WebAssembly.compileStreaming', stack: stackOf()});
                var p = origWasmCompileStreaming.apply(WebAssembly, arguments);
                wasmListExports(p, 'WebAssembly.compileStreaming');
                return p;
              };
            }
          }
          origSetTimeout = window.setTimeout;
          window.setTimeout = function(fn, ms) {
            if (typeof fn === 'string' && on()) post({kind: 'forensic', type: 'eval', url: location.href, message: 'setTimeout(string): ' + String(fn).slice(0, 500), stack: stackOf()});
            return origSetTimeout.apply(window, arguments);
          };
          origSetInterval = window.setInterval;
          window.setInterval = function(fn, ms) {
            if (typeof fn === 'string' && on()) post({kind: 'forensic', type: 'eval', url: location.href, message: 'setInterval(string): ' + String(fn).slice(0, 500), stack: stackOf()});
            return origSetInterval.apply(window, arguments);
          };
        } catch (e) {}
      }
      function unhookEvalWasm() {
        try {
          if (!window.__mjrFEvalHooked) return;
          window.__mjrFEvalHooked = false;
          if (origEvalFn) window.eval = origEvalFn;
          if (origFunctionCtor) window.Function = origFunctionCtor;
          if (window.WebAssembly) {
            if (origWasmInstantiate) WebAssembly.instantiate = origWasmInstantiate;
            if (origWasmInstantiateStreaming) WebAssembly.instantiateStreaming = origWasmInstantiateStreaming;
            if (origWasmCompile) WebAssembly.compile = origWasmCompile;
            if (origWasmCompileStreaming) WebAssembly.compileStreaming = origWasmCompileStreaming;
          }
          if (origSetTimeout) window.setTimeout = origSetTimeout;
          if (origSetInterval) window.setInterval = origSetInterval;
        } catch (e) {}
      }
      // ---- WebRTC inspection (v1.0.99): lazy like eval ----
      var origRTCPeerConnection = null;
      function hookWebRTC() {
        try {
          if (window.__mjrFRtcHooked) return;
          window.__mjrFRtcHooked = true;
          var OrigPC = window.RTCPeerConnection;
          if (!OrigPC) return;
          origRTCPeerConnection = OrigPC;
          window.RTCPeerConnection = function() {
            var pc = Reflect.construct(OrigPC, arguments);
            try {
              var cfg = arguments[0] || {};
              var servers = [];
              if (cfg.iceServers) { for (var s = 0; s < cfg.iceServers.length; s++) { var urls = cfg.iceServers[s].urls; servers.push(typeof urls === 'string' ? urls : (urls || []).join(',')); } }
              if (on()) post({kind: 'forensic', type: 'webrtc', url: location.href, message: 'RTCPeerConnection dibuat | ICE servers: ' + servers.join('; '), stack: stackOf()});
            } catch (e) {}
            try {
              pc.addEventListener('icecandidate', function(ev) {
                if (!on() || !ev.candidate) return;
                post({kind: 'forensic', type: 'webrtc', url: location.href, message: 'ICE candidate: ' + String(ev.candidate.candidate || '').slice(0, 500), stack: ''});
              });
              pc.addEventListener('datachannel', function(ev) {
                if (!on()) return;
                post({kind: 'forensic', type: 'webrtc', url: location.href, message: 'DataChannel: ' + (ev.channel && ev.channel.label ? ev.channel.label : '?'), stack: ''});
              });
            } catch (e2) {}
            try {
              var origOffer = pc.createOffer;
              if (origOffer) pc.createOffer = function() { var p = origOffer.apply(pc, arguments); try { if (p && p.then) p.then(function(o) { if (on()) post({kind: 'forensic', type: 'webrtc', url: location.href, message: 'createOffer SDP: ' + String(o && o.sdp ? o.sdp : '').slice(0, 2000), stack: ''}); }); } catch (e) {} return p; };
              var origAnswer = pc.createAnswer;
              if (origAnswer) pc.createAnswer = function() { var p = origAnswer.apply(pc, arguments); try { if (p && p.then) p.then(function(a) { if (on()) post({kind: 'forensic', type: 'webrtc', url: location.href, message: 'createAnswer SDP: ' + String(a && a.sdp ? a.sdp : '').slice(0, 2000), stack: ''}); }); } catch (e) {} return p; };
              var origSetRemote = pc.setRemoteDescription;
              if (origSetRemote) pc.setRemoteDescription = function(desc) { if (on()) post({kind: 'forensic', type: 'webrtc', url: location.href, message: 'setRemoteDescription SDP: ' + String(desc && desc.sdp ? desc.sdp : '').slice(0, 2000), stack: ''}); return origSetRemote.apply(pc, arguments); };
            } catch (e3) {}
            return pc;
          };
          window.RTCPeerConnection.prototype = OrigPC.prototype;
        } catch (e) {}
      }
      function unhookWebRTC() {
        try {
          if (!window.__mjrFRtcHooked) return;
          window.__mjrFRtcHooked = false;
          if (origRTCPeerConnection) window.RTCPeerConnection = origRTCPeerConnection;
        } catch (e) {}
      }
      // ---- IndexedDB inspection (v1.0.99): lazy like eval ----
      var origIDBOpen = null;
      var origIDBAdd = null, origIDBPut = null;
      function hookIndexedDB() {
        try {
          if (window.__mjrFIdbHooked) return;
          window.__mjrFIdbHooked = true;
          var idb = window.indexedDB;
          if (!idb || !idb.open) return;
          origIDBOpen = idb.open.bind(idb);
          idb.open = function(name, version) {
            if (on()) post({kind: 'forensic', type: 'idb', url: location.href, message: 'indexedDB.open ' + String(name) + ' v' + (version || ''), stack: stackOf()});
            var req = origIDBOpen(name, version);
            try {
              req.addEventListener('success', function() {
                try {
                  var db = req.result;
                  if (db && on()) post({kind: 'forensic', type: 'idb', url: location.href, message: 'indexedDB ' + String(name) + ' dibuka | stores: ' + Array.prototype.slice.call(db.objectStoreNames || []).join(', '), stack: ''});
                } catch (e) {}
              });
            } catch (e2) {}
            return req;
          };
          try {
            var proto = window.IDBObjectStore && window.IDBObjectStore.prototype;
            if (proto) {
              if (proto.add && !proto.add.__mjrFHooked) { origIDBAdd = proto.add; proto.add = function(v, k) { if (on()) { try { post({kind: 'forensic', type: 'idb', url: location.href, message: 'IDB add ke ' + (this.name || '?') + ' key=' + String(k === undefined ? '' : k) + ' val=' + String(typeof v === 'string' ? v : JSON.stringify(v)).slice(0, 200), stack: ''}); } catch (e) {} } return origIDBAdd.apply(this, arguments); }; proto.add.__mjrFHooked = true; }
              if (proto.put && !proto.put.__mjrFHooked) { origIDBPut = proto.put; proto.put = function(v, k) { if (on()) { try { post({kind: 'forensic', type: 'idb', url: location.href, message: 'IDB put ke ' + (this.name || '?') + ' key=' + String(k === undefined ? '' : k) + ' val=' + String(typeof v === 'string' ? v : JSON.stringify(v)).slice(0, 200), stack: ''}); } catch (e) {} } return origIDBPut.apply(this, arguments); }; proto.put.__mjrFHooked = true; }
            }
          } catch (e3) {}
        } catch (e) {}
      }
      function unhookIndexedDB() {
        try {
          if (!window.__mjrFIdbHooked) return;
          window.__mjrFIdbHooked = false;
          if (window.indexedDB && origIDBOpen) window.indexedDB.open = origIDBOpen;
          var proto = window.IDBObjectStore && window.IDBObjectStore.prototype;
          if (proto) { if (origIDBAdd) proto.add = origIDBAdd; if (origIDBPut) proto.put = origIDBPut; }
        } catch (e) {}
      }
      // ---- Service Worker & Cache snapshot (v1.0.99): on demand ----
      function swCacheSnapshot() {
        try {
          if (!on()) return;
          if (navigator.serviceWorker && navigator.serviceWorker.getRegistrations) {
            navigator.serviceWorker.getRegistrations().then(function(regs) {
              if (!on()) return;
              if (!regs.length) { post({kind: 'forensic', type: 'sw', url: location.href, message: 'ServiceWorker: tidak ada yang terdaftar', stack: ''}); return; }
              for (var i = 0; i < regs.length; i++) {
                var r = regs[i];
                var scriptUrl = '';
                try { scriptUrl = (r.active && r.active.scriptURL) || (r.installing && r.installing.scriptURL) || (r.waiting && r.waiting.scriptURL) || ''; } catch (e) {}
                post({kind: 'forensic', type: 'sw', url: location.href, message: 'ServiceWorker scope=' + (r.scope || '') + ' script=' + scriptUrl, stack: ''});
              }
            }).catch(function() {});
          }
          if (window.caches && caches.keys) {
            caches.keys().then(function(names) {
              if (!on()) return;
              if (!names.length) { post({kind: 'forensic', type: 'sw', url: location.href, message: 'Cache Storage: kosong', stack: ''}); return; }
              for (var n = 0; n < Math.min(names.length, 5); n++) {
                (function(cacheName) {
                  caches.open(cacheName).then(function(c) { return c.keys(); }).then(function(keys) {
                    if (!on()) return;
                    var urls = [];
                    for (var k = 0; k < Math.min(keys.length, 20); k++) { urls.push(keys[k].url || ''); }
                    post({kind: 'forensic', type: 'sw', url: location.href, message: 'Cache ' + cacheName + ' (' + keys.length + ' entri): ' + urls.join(', ').slice(0, 2000), stack: ''});
                  }).catch(function() {});
                })(names[n]);
              }
            }).catch(function() {});
          }
        } catch (e) {}
      }
      window.__mjrForensicsSwSnapshot = swCacheSnapshot;
      // ---- Performance / waterfall snapshot (v1.0.99): on demand ----
      function perfSnapshot() {
        try {
          if (!on()) return;
          var out = { navigation: null, resources: [] };
          try {
            var navs = performance.getEntriesByType('navigation');
            if (navs && navs.length) { var nv = navs[0]; out.navigation = { url: location.href, start: Math.round(nv.startTime || 0), dur: Math.round(nv.duration || 0), dcl: Math.round(nv.domContentLoadedEventEnd || 0), load: Math.round(nv.loadEventEnd || 0), tx: nv.transferSize || 0 }; }
          } catch (e) {}
          try {
            var res = performance.getEntriesByType('resource') || [];
            for (var i = 0; i < Math.min(res.length, 200); i++) {
              var r = res[i];
              out.resources.push({ name: r.name || '', type: r.initiatorType || '', start: Math.round(r.startTime || 0), dur: Math.round(r.duration || 0), tx: r.transferSize || 0, body: r.decodedBodySize || 0 });
            }
          } catch (e2) {}
          post({kind: 'forensic', type: 'perf', url: location.href, message: JSON.stringify(out).slice(0, 60000), stack: ''});
        } catch (e3) {}
      }
      window.__mjrForensicsPerfSnapshot = perfSnapshot;
      // ---- Izin, error halaman, SPA/postMessage/form, storage, watchdog
      // (v1.2.52): semua hook hanya MENCATAT panggilan + metadata.
      // Nilai sensitif (isi clipboard, koordinat tepat, isi form, payload
      // postMessage, nilai cookie/storage) TIDAK PERNAH dicatat.
      function hookForensicExtras() {
        if (window.__mjrFExtrasHooked) return;
        window.__mjrFExtrasHooked = true;
        try {
          if (navigator.geolocation) {
            var geo = navigator.geolocation;
            if (geo.getCurrentPosition && !geo.getCurrentPosition.__mjrFHooked) {
              var origGetPos = geo.getCurrentPosition.bind(geo);
              geo.getCurrentPosition = function(ok, err, opts) {
                if (on()) post({kind: 'forensic', type: 'permission', url: location.href, message: 'geolocation.getCurrentPosition dipanggil', stack: stackOf()});
                function ok2(pos) {
                  if (on()) {
                    var lat = 0, lon = 0;
                    try { lat = Math.round(pos.coords.latitude * 100) / 100; lon = Math.round(pos.coords.longitude * 100) / 100; } catch (e) {}
                    post({kind: 'forensic', type: 'permission', url: location.href, message: 'geolocation.getCurrentPosition: diizinkan (koordinat dibulatkan: ' + lat + ', ' + lon + ')', stack: ''});
                  }
                  if (ok) ok(pos);
                }
                function err2(e) {
                  if (on()) post({kind: 'forensic', type: 'permission', url: location.href, message: 'geolocation.getCurrentPosition: ditolak/gagal (' + (e && e.code) + ')', stack: ''});
                  if (err) err(e);
                }
                return origGetPos(ok2, err2, opts);
              };
              geo.getCurrentPosition.__mjrFHooked = true;
            }
            if (geo.watchPosition && !geo.watchPosition.__mjrFHooked) {
              var origWatch = geo.watchPosition.bind(geo);
              geo.watchPosition = function(ok, err, opts) {
                if (on()) post({kind: 'forensic', type: 'permission', url: location.href, message: 'geolocation.watchPosition dipanggil', stack: stackOf()});
                return origWatch(function(pos) { if (ok) ok(pos); }, function(e) { if (err) err(e); }, opts);
              };
              geo.watchPosition.__mjrFHooked = true;
            }
          }
          if (navigator.clipboard) {
            var cb = navigator.clipboard;
            ['read', 'readText', 'write', 'writeText'].forEach(function(fn) {
              if (cb[fn] && !cb[fn].__mjrFHooked) {
                var origCb = cb[fn].bind(cb);
                cb[fn] = function() {
                  if (on()) post({kind: 'forensic', type: 'permission', url: location.href, message: 'clipboard.' + fn + ' dipanggil (isi TIDAK dicatat)', stack: stackOf()});
                  var p = origCb.apply(cb, arguments);
                  if (p && p.then) {
                    p.then(function() { if (on()) post({kind: 'forensic', type: 'permission', url: location.href, message: 'clipboard.' + fn + ': berhasil (isi TIDAK dicatat)', stack: ''}); },
                           function(e) { if (on()) post({kind: 'forensic', type: 'permission', url: location.href, message: 'clipboard.' + fn + ': gagal (' + (e && e.name ? e.name : 'error') + ')', stack: ''}); });
                  }
                  return p;
                };
                cb[fn].__mjrFHooked = true;
              }
            });
          }
          if (navigator.mediaDevices) {
            var md = navigator.mediaDevices;
            ['getUserMedia', 'getDisplayMedia'].forEach(function(fn) {
              if (md[fn] && !md[fn].__mjrFHooked) {
                var origMd = md[fn].bind(md);
                md[fn] = function(constraints) {
                  var keys = '';
                  try { keys = constraints ? Object.keys(constraints).join(',') : ''; } catch (e) { keys = ''; }
                  if (on()) post({kind: 'forensic', type: 'permission', url: location.href, message: 'mediaDevices.' + fn + ' dipanggil (constraints: ' + keys + ')', stack: stackOf()});
                  var p = origMd.apply(md, arguments);
                  if (p && p.then) {
                    p.then(function() { if (on()) post({kind: 'forensic', type: 'permission', url: location.href, message: 'mediaDevices.' + fn + ': diizinkan', stack: ''}); },
                           function(e) { if (on()) post({kind: 'forensic', type: 'permission', url: location.href, message: 'mediaDevices.' + fn + ': ditolak (' + (e && e.name ? e.name : 'error') + ')', stack: ''}); });
                  }
                  return p;
                };
                md[fn].__mjrFHooked = true;
              }
            });
          }
          if (window.Notification && Notification.requestPermission && !Notification.requestPermission.__mjrFHooked) {
            var origNP = Notification.requestPermission;
            Notification.requestPermission = function() {
              if (on()) post({kind: 'forensic', type: 'permission', url: location.href, message: 'Notification.requestPermission dipanggil', stack: stackOf()});
              var p = origNP.apply(this, arguments);
              if (p && p.then) { p.then(function(r) { if (on()) post({kind: 'forensic', type: 'permission', url: location.href, message: 'Notification.requestPermission: ' + r, stack: ''}); }); }
              return p;
            };
            Notification.requestPermission.__mjrFHooked = true;
          }
          if (!window.__mjrFErrHooked) {
            window.__mjrFErrHooked = true;
            var prevOnError = window.onerror;
            window.onerror = function(msg, src, line, col, err) {
              try {
                if (on()) {
                  var st = '';
                  try { st = err && err.stack ? String(err.stack).slice(0, 1000) : ''; } catch (e) { st = ''; }
                  post({kind: 'forensic', type: 'console', url: location.href, message: 'onerror: ' + String(msg).slice(0, 500) + ' @ ' + (src || '') + ':' + line + ':' + col, stack: st});
                }
              } catch (e2) {}
              if (prevOnError) { try { return prevOnError.apply(this, arguments); } catch (e3) {} }
              return false;
            };
            window.addEventListener('unhandledrejection', function(ev) {
              try {
                if (on()) {
                  var reason = '';
                  try { reason = ev.reason ? String(ev.reason.message || ev.reason).slice(0, 500) : ''; } catch (e) { reason = ''; }
                  post({kind: 'forensic', type: 'console', url: location.href, message: 'unhandledrejection: ' + reason, stack: ''});
                }
              } catch (e2) {}
            });
            if (window.console && console.error && !console.error.__mjrFHooked) {
              var origConsoleError = console.error.bind(console);
              console.error = function() {
                try {
                  if (on()) {
                    var parts = [];
                    for (var i = 0; i < arguments.length && i < 4; i++) { try { parts.push(String(arguments[i]).slice(0, 300)); } catch (e) {} }
                    post({kind: 'forensic', type: 'console', url: location.href, message: 'console.error: ' + parts.join(' '), stack: ''});
                  }
                } catch (e) {}
                return origConsoleError.apply(console, arguments);
              };
              console.error.__mjrFHooked = true;
            }
          }
          if (window.history) {
            ['pushState', 'replaceState'].forEach(function(fn) {
              var h = window.history;
              if (h[fn] && !h[fn].__mjrFHooked) {
                var origHist = h[fn].bind(h);
                h[fn] = function(state, title, url) {
                  var old = location.href, next = old;
                  try { next = url ? new URL(url, location.href).href : old; } catch (e) {}
                  if (on()) post({kind: 'forensic', type: 'dom', url: location.href, message: 'Navigasi SPA (' + fn + '): ' + old + ' -> ' + next, stack: ''});
                  return origHist.apply(h, arguments);
                };
                h[fn].__mjrFHooked = true;
              }
            });
            window.addEventListener('popstate', function() { if (on()) post({kind: 'forensic', type: 'dom', url: location.href, message: 'Navigasi SPA (popstate): ' + location.href, stack: ''}); });
            window.addEventListener('hashchange', function() { if (on()) post({kind: 'forensic', type: 'dom', url: location.href, message: 'Navigasi SPA (hashchange): ' + location.href, stack: ''}); });
          }
          if (!window.__mjrFPostMsgHooked) {
            window.__mjrFPostMsgHooked = true;
            var origPM = window.postMessage.bind(window);
            window.postMessage = function(data, targetOrigin) {
              try {
                if (on()) {
                  var sz = 0, tp = typeof data;
                  try { sz = (typeof data === 'string') ? data.length : ((data && data.byteLength) || 0); } catch (e) { sz = 0; }
                  post({kind: 'forensic', type: 'dom', url: location.href, message: 'postMessage keluar -> origin ' + String(targetOrigin) + ' (tipe ' + tp + ', ' + sz + ' byte; payload TIDAK dicatat)', stack: ''});
                }
              } catch (e) {}
              return origPM.apply(window, arguments);
            };
            window.addEventListener('message', function(ev) {
              try {
                if (on()) {
                  var sz2 = 0, tp2 = typeof ev.data;
                  try { sz2 = (typeof ev.data === 'string') ? ev.data.length : ((ev.data && ev.data.byteLength) || 0); } catch (e) { sz2 = 0; }
                  post({kind: 'forensic', type: 'dom', url: location.href, message: 'postMessage masuk dari ' + String(ev.origin) + ' (tipe ' + tp2 + ', ' + sz2 + ' byte; payload TIDAK dicatat)', stack: ''});
                }
              } catch (e) {}
            });
          }
          if (!window.__mjrFFormHooked) {
            window.__mjrFFormHooked = true;
            document.addEventListener('submit', function(ev) {
              try {
                if (!on()) return;
                var f = ev.target;
                var names = [];
                try {
                  var els = f.elements || [];
                  for (var i = 0; i < els.length && names.length < 20; i++) { var nm = els[i].name; if (nm) names.push(nm); }
                } catch (e) {}
                var act = '';
                try { act = f.action || ''; } catch (e) {}
                post({kind: 'forensic', type: 'dom', url: location.href, message: 'Form submit: action=' + act + ' fields=' + names.join(',') + ' (nilai TIDAK dicatat)', stack: ''});
              } catch (e) {}
            }, true);
          }
          if (!window.__mjrFStorageHooked) {
            window.__mjrFStorageHooked = true;
            try {
              var cookieDesc = Object.getOwnPropertyDescriptor(Document.prototype, 'cookie') || Object.getOwnPropertyDescriptor(document, 'cookie');
              if (cookieDesc && cookieDesc.set && cookieDesc.configurable !== false) {
                var origCookieSet = cookieDesc.set;
                var cookieTarget = Object.getOwnPropertyDescriptor(Document.prototype, 'cookie') ? Document.prototype : document;
                Object.defineProperty(cookieTarget, 'cookie', {
                  configurable: true,
                  enumerable: cookieDesc.enumerable !== false,
                  get: cookieDesc.get,
                  set: function(v) {
                    try {
                      if (on()) {
                        var s = String(v);
                        var name = s.split('=')[0].trim();
                        var attrs = [];
                        var parts = s.split(';');
                        for (var i = 1; i < parts.length; i++) { var a = parts[i].trim().split('=')[0].trim(); if (a) attrs.push(a); }
                        post({kind: 'forensic', type: 'storage', url: location.href, message: 'Cookie ditulis: ' + name + ' attrs=' + attrs.join(',') + ' (nilai TIDAK dicatat)', stack: ''});
                      }
                    } catch (e) {}
                    return origCookieSet.call(this, v);
                  }
                });
              }
            } catch (e) {}
            try {
              var storageProto = window.Storage && Storage.prototype;
              if (storageProto) {
                if (storageProto.setItem && !storageProto.setItem.__mjrFHooked) {
                  var origSetItem = storageProto.setItem;
                  storageProto.setItem = function(k, v) {
                    try {
                      if (on()) {
                        var which = 'storage';
                        try { which = (this === window.localStorage) ? 'localStorage' : (this === window.sessionStorage) ? 'sessionStorage' : 'storage'; } catch (e) {}
                        post({kind: 'forensic', type: 'storage', url: location.href, message: which + '.setItem key=' + String(k) + ' valueLen=' + String(v).length + ' (nilai TIDAK dicatat)', stack: ''});
                      }
                    } catch (e) {}
                    return origSetItem.apply(this, arguments);
                  };
                  storageProto.setItem.__mjrFHooked = true;
                }
                if (storageProto.removeItem && !storageProto.removeItem.__mjrFHooked) {
                  var origRemoveItem = storageProto.removeItem;
                  storageProto.removeItem = function(k) {
                    try { if (on()) post({kind: 'forensic', type: 'storage', url: location.href, message: 'storage.removeItem key=' + String(k), stack: ''}); } catch (e) {}
                    return origRemoveItem.apply(this, arguments);
                  };
                  storageProto.removeItem.__mjrFHooked = true;
                }
                if (storageProto.clear && !storageProto.clear.__mjrFHooked) {
                  var origClear = storageProto.clear;
                  storageProto.clear = function() {
                    try {
                      if (on()) {
                        var n = 0;
                        try { n = this.length || 0; } catch (e) {}
                        post({kind: 'forensic', type: 'storage', url: location.href, message: 'storage.clear (' + n + ' kunci dihapus; nilai TIDAK dicatat)', stack: ''});
                      }
                    } catch (e) {}
                    return origClear.apply(this, arguments);
                  };
                  storageProto.clear.__mjrFHooked = true;
                }
              }
            } catch (e) {}
          }
          if (!window.__mjrFWatchdog) {
            window.__mjrFWatchdog = true;
            var wrappedFetch = window.fetch;
            var wrappedOpen = XMLHttpRequest.prototype.open;
            try { if (wrappedFetch) wrappedFetch.__mjrFHooked = true; } catch (e) {}
            try { if (wrappedOpen) wrappedOpen.__mjrFHooked = true; } catch (e) {}
            setInterval(function() {
              try {
                if (!on()) return;
                var fBad = false, oBad = false;
                try { fBad = (window.fetch !== wrappedFetch) && !window.fetch.__mjrFHooked; } catch (e) { fBad = false; }
                try { oBad = (XMLHttpRequest.prototype.open !== wrappedOpen) && !XMLHttpRequest.prototype.open.__mjrFHooked; } catch (e) { oBad = false; }
                if (fBad || oBad) {
                  var now = Date.now();
                  if (now - (window.__mjrFWatchLast || 0) < 5000) return;
                  window.__mjrFWatchLast = now;
                  if (fBad) { try { window.fetch = wrappedFetch; } catch (e) {} }
                  if (oBad) { try { XMLHttpRequest.prototype.open = wrappedOpen; } catch (e) {} }
                  post({kind: 'forensic', type: 'dom', url: location.href, message: 'Hook dilepas halaman, dipasang ulang (fetch/XHR)', stack: ''});
                }
              } catch (e) {}
            }, 5000);
          }
        } catch (e) {}
      }
      window.__mjrForensicsHookEval = hookEvalWasm;
      window.__mjrForensicsUnhookEval = unhookEvalWasm;
      window.__mjrForensicsHookRTC = hookWebRTC;
      window.__mjrForensicsUnhookRTC = unhookWebRTC;
      window.__mjrForensicsHookIDB = hookIndexedDB;
      window.__mjrForensicsUnhookIDB = unhookIndexedDB;
      hookDom();
      hookTracking();
      hookBeaconSSE();
      hookEME();
      hookForensicExtras();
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
        // Token bocor di URL (item 37): nilai query apa pun — bukan cuma
        // nama parameter yang dikenal — yang bentuknya JWT atau secret
        // panjang. URL dicatat server/proxy/log, jadi token di URL bisa
        // dipakai siapa pun yang melihat log.
        if let url = URL(string: event.url), let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            var seen = Set(out.map { $0.value })
            func looksLikeSecret(_ v: String) -> Bool {
                guard v.count >= 24 else { return false }
                var letters = 0, digits = 0, other = 0
                for ch in v {
                    if ch.isLetter { letters += 1 }
                    else if ch.isNumber { digits += 1 }
                    else if "_-+/=".contains(ch) { continue }
                    else { other += 1 }
                }
                if other > 0 { return false }
                if digits == 0 { return false }
                return letters > 0
            }
            for item in items {
                guard let value = item.value, !value.isEmpty else { continue }
                if seen.contains(shortToken(value)) { continue }
                if let jwt = decodeJWT(value) {
                    var detail = "JWT di URL · alg " + jwt.alg
                    if !jwt.exp.isEmpty { detail += " · exp " + jwt.exp }
                    detail += " — URL tersimpan di log server/proxy, siapa pun yang melihat log bisa memakai token ini"
                    out.append(TokenFinding(kind: "JWT", location: "Query: " + item.name + " (URL)", name: item.name, value: shortToken(value), detail: detail))
                    seen.insert(shortToken(value))
                } else if looksLikeSecret(value) {
                    out.append(TokenFinding(kind: "Token", location: "Query: " + item.name + " (URL)", name: item.name, value: shortToken(value),
                                            detail: "token bocor di URL — URL tersimpan di log server/proxy, siapa pun yang melihat log bisa memakai token ini"))
                    seen.insert(shortToken(value))
                }
            }
            // JWT di segmen path (misal /video/<jwt>/playlist.m3u8).
            for seg in (URL(string: event.url)?.path ?? "").split(separator: "/") {
                let v = String(seg)
                if seen.contains(shortToken(v)) { continue }
                if let jwt = decodeJWT(v) {
                    var detail = "JWT di path URL · alg " + jwt.alg
                    if !jwt.exp.isEmpty { detail += " · exp " + jwt.exp }
                    detail += " — URL tersimpan di log server/proxy"
                    out.append(TokenFinding(kind: "JWT", location: "Path (URL)", name: "path", value: shortToken(v), detail: detail))
                    seen.insert(shortToken(v))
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
        var drm = ""
        var drmKeyURI = ""
        var drmKeyIV = ""
        for line in body.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("#EXT-X-KEY") {
                let attrs = parseKeyAttrs(String(t.dropFirst("#EXT-X-KEY:".count)))
                let method = attrs["METHOD"] ?? ""
                let uri = attrs["URI"] ?? ""
                let format = attrs["KEYFORMAT"] ?? ""
                drmKeyURI = uri
                drmKeyIV = attrs["IV"] ?? ""
                if method == "SAMPLE-AES" || method == "SAMPLE-AES-CTR" {
                    if format.lowercased().contains("streamingkeydelivery") || uri.hasPrefix("skd://") { drm = "FairPlay (SAMPLE-AES)" }
                    else if format.lowercased().contains("edef8ba9") { drm = "Widevine (" + method + ")" }
                    else if format.lowercased().contains("9a04f079") { drm = "PlayReady (" + method + ")" }
                    else { drm = "DRM (" + method + ")" }
                } else if method == "AES-128" {
                    drm = "AES-128 (enkripsi segmen, bukan DRM)"
                }
            }
            if t.hasPrefix("#EXT-X-STREAM-INF") { variants += 1 }
            else if !t.isEmpty && !t.hasPrefix("#") { segments += 1 }
        }
        let tokenParams = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .compactMap { item -> String? in
                guard let v = item.value, !v.isEmpty else { return nil }
                return item.name + "=" + shortToken(v, limit: 40)
            }
        return M3U8Info(variants: variants, segments: segments, tokenParams: tokenParams, isMaster: variants > 0, drm: drm, drmKeyURI: drmKeyURI, drmKeyIV: drmKeyIV)
    }

    /// Ambil resolusi "1920x1080" dari videoState ("... 1920x1080 rs4").
    static func parseResolution(_ s: String) -> (Int, Int)? {
        for token in s.split(separator: " ") {
            let parts = token.split(separator: "x")
            if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 {
                return (w, h)
            }
        }
        return nil
    }

    /// Cari jejak watermark sesi di URL: parameter sesi/token/uid yang
    /// panjang, atau UUID di path. Mengembalikan deskripsi singkat.
    static func sessionWatermark(in url: String) -> String? {
        guard let comps = URLComponents(string: url) else { return nil }
        let names = ["session", "sessionid", "sid", "token", "uid", "user", "viewer", "device"]
        for item in comps.queryItems ?? [] {
            if names.contains(item.name.lowercased()), let v = item.value, v.count >= 12 {
                return item.name + "=" + String(v.prefix(8)) + "…"
            }
        }
        let uuidPattern = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
        if let range = url.range(of: uuidPattern, options: .regularExpression) {
            return "UUID di URL: " + String(url[range].prefix(18)) + "…"
        }
        return nil
    }    /// Satu entri pssh mentah per KID (item 17).
    struct DrmPsshEntry: Codable {
        var hex: String = ""
        var system: String = ""
        var firstSeen: Date = Date()
    }

    static func drmPsshURL() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("mjr-drm-pssh.json")
    }

    static func loadDrmPssh() -> [String: [String: DrmPsshEntry]] {
        guard let data = try? Data(contentsOf: drmPsshURL()),
              let db = try? JSONDecoder().decode([String: [String: DrmPsshEntry]].self, from: data) else { return [:] }
        return db
    }

    /// Simpan pssh mentah per KID (item 17). Dipanggil dari appendForensic.
    static func saveDrmPssh(host: String, kids: [String], hex: String, system: String) {
        guard !kids.isEmpty, !hex.isEmpty else { return }
        var db = loadDrmPssh()
        var perHost = db[host] ?? [:]
        for kid in kids where perHost[kid] == nil {
            perHost[kid] = DrmPsshEntry(hex: hex, system: system, firstSeen: Date())
        }
        db[host] = perHost
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(db) { try? data.write(to: drmPsshURL()) }
    }    /// Diagnosis "kenapa video nggak jalan" dari event DRM + request di
    /// satu host. Kembalikan (level: error/warning/ok, teks).
    static func diagnoseDRM(hostEvents: [ForensicEvent]) -> [(level: String, text: String)] {
        var out: [(String, String)] = []
        let drm = hostEvents.filter { $0.kind == .drm }
        if drm.isEmpty {
            return [("ok", "Tidak ada event DRM di rekaman ini — halaman tidak memakai DRM (atau rekaman dimulai setelah DRM diinisialisasi).")]
        }
        let licReqs = hostEvents.filter { $0.kind == .request && $0.drmLicense }
        for r in licReqs where r.status >= 400 {
            out.append(("error", "Request lisensi gagal: HTTP \(r.status) — \(r.method) \(r.url). Server menolak; cek token/otentikasi di header request."))
        }
        for e in drm where e.algo == "keysystem" && e.message.contains("DITOLAK") {
            out.append(("error", "Akses DRM DITOLAK: \(e.keyInfo) — perangkat/browser ini tidak mendukung sistem tersebut."))
        }
        for e in drm where e.algo == "keystatus" {
            let m = e.message.lowercased()
            if m.contains("expired") || m.contains("output-restricted") || m.contains("internal-error") || m.contains("output-downscaled") {
                out.append(("warning", "Status kunci bermasalah: \(e.message) — kunci tidak usable, video bisa mentok."))
            }
        }
        let hasLicenseEvent = drm.contains { $0.algo == "license" }
        if hasLicenseEvent && licReqs.isEmpty {
            out.append(("warning", "Lisensi diminta CDM tapi request server lisensinya tidak tertangkap — mungkin dikirim sebelum rekaman dimulai, atau bukan lewat fetch/XHR."))
        }
        let manifestDRM = drm.contains { $0.algo == "m3u8" || $0.algo == "mpd" }
        let hasKeys = drm.contains { $0.algo == "setMediaKeys" || !$0.drmKids.isEmpty }
        if manifestDRM && !hasKeys {
            out.append(("warning", "Manifest ter-DRM tapi tidak ada MediaKeys/KID tercatat — video belum sampai tahap minta kunci (belum diputar?)."))
        }
        if out.isEmpty {
            out.append(("ok", "Tidak ada masalah terdeteksi dari rekaman ini — lisensi OK, kunci usable."))
        }
        return out
    }

    /// base64url (kunci ClearKey) -> hex. Dipakai perintah ffmpeg/shaka.
    static func hexFromBase64URL(_ s: String) -> String {
        var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return "" }
        return data.map { String(format: "%02x", $0) }.joined()
    }    /// Pindai respons/body API streaming: sistem DRM yang disebut +
    /// URL server lisensi (atau skd:// FairPlay). Dipakai untuk menandai
    /// API pemutar yang mengeluarkan stream ter-DRM.
    static func parseApiDRM(resBody: String, reqBody: String) -> (systems: [String], licenseURL: String) {
        let hay = (resBody + "\n" + reqBody).lowercased()
        var systems: [String] = []
        if hay.contains("widevine") { systems.append("Widevine") }
        if hay.contains("playready") { systems.append("PlayReady") }
        if hay.contains("fairplay") { systems.append("FairPlay") }
        if hay.contains("clearkey") { systems.append("ClearKey") }
        let lower = resBody + "\n" + reqBody
        var licenseURL = ""
        // Cari URL yang berbau lisensi di dalam body (JSON "licenseUrl").
        var idx = lower.startIndex
        while let r = lower[idx...].range(of: "http", options: .caseInsensitive) {
            var end = r.lowerBound
            while end < lower.endIndex && !"\"' ,<>}]\n".contains(lower[end]) { end = lower.index(after: end) }
            let url = String(lower[r.lowerBound..<end])
            let u = url.lowercased()
            if u.contains("license") || u.contains("licence") || u.contains("widevine") || u.contains("playready") || u.contains("fairplay") || u.contains("drm") || u.contains("getkey") {
                licenseURL = url
                break
            }
            idx = end
        }
        if licenseURL.isEmpty, let r = lower.range(of: "skd://", options: .caseInsensitive) {
            var end = r.lowerBound
            while end < lower.endIndex && !"\"' ,<>}]\n".contains(lower[end]) { end = lower.index(after: end) }
            licenseURL = String(lower[r.lowerBound..<end])
        }
        return (systems, licenseURL)
    }
    /// Parse atribut `K="v",K2="v2"` dari baris #EXT-X-KEY (koma di dalam
    /// tanda kutip tidak memisahkan atribut).
    static func parseKeyAttrs(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        var key = "", value = "", inQuotes = false, readingKey = true
        func flush() {
            if !key.isEmpty { out[key] = value }
            key = ""; value = ""; readingKey = true
        }
        for ch in s {
            if ch == "\"" { inQuotes.toggle(); continue }
            if ch == "=" && !inQuotes && readingKey { readingKey = false; continue }
            if ch == "," && !inQuotes { flush(); continue }
            if readingKey { key.append(ch) } else { value.append(ch) }
        }
        flush()
        return out
    }

    /// Urai pssh box (initData DRM) jadi (sistem, KID). Dipakai untuk
    /// cenc:pssh di MPD DASH; hook JS melakukan hal yang sama untuk EME.
    static func parsePssh(_ data: Data) -> (system: String, kids: [String]) {
        guard data.count >= 32,
              data[4] == 0x70, data[5] == 0x73, data[6] == 0x73, data[7] == 0x68 else { return ("", []) }
        func uuidHex(_ bytes: [UInt8]) -> String {
            let h = bytes.map { String(format: "%02x", $0) }.joined()
            return String(h.prefix(8)) + "-" + String(h.dropFirst(8).prefix(4)) + "-" + String(h.dropFirst(12).prefix(4)) + "-" + String(h.dropFirst(16).prefix(4)) + "-" + String(h.dropFirst(20))
        }
        let system: String
        switch uuidHex(Array(data[12..<28])) {
        case "edef8ba9-79d6-4ace-a3c8-27dcd51d21ed": system = "Widevine"
        case "9a04f079-9840-4286-ab92-e65be0885f95": system = "PlayReady"
        case "1077efec-c0b2-4d02-ace3-3c1e52e2fb4b": system = "Common (cenc)"
        default: system = uuidHex(Array(data[12..<28]))
        }
        var kids: [String] = []
        if data[8] >= 1 && data.count >= 36 {
            let count = Int(data[28]) << 24 | Int(data[29]) << 16 | Int(data[30]) << 8 | Int(data[31])
            var off = 32
            for _ in 0..<count {
                guard off + 16 <= data.count else { break }
                kids.append(uuidHex(Array(data[off..<(off + 16)])))
                off += 16
            }
        }
        return (system, kids)
    }

    /// Pindai MPD DASH: sistem DRM (dari schemeIdUri) + pssh (cenc:pssh
    /// base64 -> KID). Kembalikan (sistem, KID, hex pssh pertama) —
    /// kosong kalau tidak terproteksi.
    static func parseMPD(_ body: String) -> (systems: [String], kids: [String], psshHex: String) {
        var systems: [String] = []
        var kids: [String] = []
        var psshHex = ""
        var searchFrom = body.startIndex
        while let r = body[searchFrom...].range(of: "schemeIdUri") {
            let rest = body[r.upperBound...]
            guard let q1 = rest.firstIndex(of: "\""), let q2 = rest[rest.index(after: q1)...].firstIndex(of: "\"") else { break }
            let value = String(rest[rest.index(after: q1)..<q2]).lowercased()
            let name: String?
            if value.contains("edef8ba9") { name = "Widevine" }
            else if value.contains("9a04f079") { name = "PlayReady" }
            else if value.contains("1077efec") { name = "Common (cenc)" }
            else if value.contains("f239e769") { name = "Adobe Primetime" }
            else if value.contains("fairplay") { name = "FairPlay" }
            else { name = nil }
            if let n = name, !systems.contains(n) { systems.append(n) }
            searchFrom = q2
        }
        searchFrom = body.startIndex
        while let r = body[searchFrom...].range(of: "cenc:pssh") {
            let rest = body[r.upperBound...]
            guard let gt = rest.firstIndex(of: ">"), let lt = rest[gt...].firstIndex(of: "<") else { break }
            let b64 = String(rest[rest.index(after: gt)..<lt]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = Data(base64Encoded: b64), !data.isEmpty {
                let parsed = parsePssh(data)
                if !parsed.system.isEmpty && !systems.contains(parsed.system) { systems.append(parsed.system) }
                for k in parsed.kids where !kids.contains(k) { kids.append(k) }
                if psshHex.isEmpty { psshHex = data.prefix(64).map { String(format: "%02x", $0) }.joined() }
            }
            searchFrom = lt
        }
        return (systems, kids, psshHex)
    }
    /// Replace variable parts of a signed message with placeholders so
    /// the recipe shows the template, not one frozen sample.
    static func templateMessage(_ message: String) -> (String, [String]) {
        var out = message
        var varies: [String] = []
        if let re = try? NSRegularExpression(pattern: "\\b1[0-9]{9}\\b") {
            let range = NSRange(out.startIndex..., in: out)
            if re.firstMatch(in: out, range: range) != nil { varies.append("timestamp unix (10 digit)") }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "<timestamp>")
        }
        if let re = try? NSRegularExpression(pattern: "\\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\\b") {
            let range = NSRange(out.startIndex..., in: out)
            if re.firstMatch(in: out, range: range) != nil { varies.append("UUID") }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "<uuid>")
        }
        if let re = try? NSRegularExpression(pattern: "\\b[0-9a-fA-F]{32,}\\b") {
            let range = NSRange(out.startIndex..., in: out)
            if re.firstMatch(in: out, range: range) != nil { varies.append("nilai hex panjang (acak)") }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "<acak-hex>")
        }
        return (out, varies)
    }

    /// Operation name of a GraphQL request body, if any.
    static func gqlOperationName(_ body: String) -> String {
        if let r = body.range(of: "\"operationName\"") {
            let rest = body[r.upperBound...]
            if let q1 = rest.firstIndex(of: "\""), let q2 = rest[rest.index(after: q1)...].firstIndex(of: "\"") {
                let name = String(rest[rest.index(after: q1)..<q2])
                if !name.isEmpty { return name }
            }
        }
        for kw in ["query ", "mutation "] {
            if let r = body.range(of: kw) {
                let rest = body[r.upperBound...]
                let name = rest.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
                let clean = name.trimmingCharacters(in: CharacterSet(charactersIn: "({"))
                if !clean.isEmpty { return clean }
            }
        }
        return ""
    }

    /// Assemble the step-by-step recipe for one token finding.
    static func buildRecipe(token: TokenFinding, hostEvents: [ForensicEvent]) -> TokenRecipe {
        let title = "Resep token: " + token.name + " (" + token.kind + ")"
        var steps: [String] = []
        steps.append("Token muncul di " + token.location + " sebagai " + token.name + " = " + token.value + ".")
        var canRegenerate = false
        var key = ""
        var algo = ""
        var messageTemplate = ""
        if token.kind == "HMAC", let link = token.linkedHMAC, let hmac = hostEvents.first(where: { $0.id.uuidString == link }) {
            let algoLabel = hmac.algo + (hmac.hash.isEmpty ? "" : "-" + hmac.hash)
            steps.append("Token ini dibuat oleh " + algoLabel + " — nilainya sama persis dengan hasil HMAC yang terekam.")
            let (template, varies) = templateMessage(hmac.message)
            steps.append("Pesan yang ditandatangani: " + template + (varies.isEmpty ? "" : " — bagian yang berubah tiap request: " + varies.joined(separator: ", ") + "."))
            let keys = hostEvents.filter { $0.kind == .key && $0.time <= hmac.time }
            if let k = keys.last, !k.keyInfo.isEmpty {
                let mat = k.keyInfo
                steps.append("Kunci: " + String(mat.prefix(60)) + (mat.count > 60 ? "…" : "") + " (tertangkap saat importKey — lihat event Kunci).")
                canRegenerate = true
                key = mat
                algo = hmac.hash.isEmpty ? "SHA-1" : hmac.hash
                messageTemplate = template
            } else {
                steps.append("Kunci: tidak tertangkap lewat importKey — kemungkinan hardcoded di bundle JS halaman (cek Pemindai Secret di JS).")
            }
            let caller = hmac.stack.split(separator: "\n").first.map(String.init) ?? ""
            if !caller.isEmpty { steps.append("Dibuat oleh: " + caller + ".") }
            if !hmac.hex.isEmpty { steps.append("Hasil HMAC (hex): " + String(hmac.hex.prefix(80)) + ".") }
            steps.append(canRegenerate ? "Bisa dibuat ulang: YA — jalankan resep yang sama dengan nilai baru untuk bagian yang berubah (tombol Generate token)." : "Bisa dibuat ulang: TIDAK dari app — kunci tidak tertangkap; token hanya bisa dipakai ulang sampai kedaluwarsa.")
        } else if token.kind == "JWT" {
            steps.append("JWT — header + payload bisa dibaca di detail (alg, exp, iss, sub).")
            let algs = ["HS256", "HS384", "HS512", "RS256", "RS384", "RS512", "ES256"]
            algo = algs.first(where: { token.detail.contains($0) }) ?? "HS256"
            let keys = hostEvents.filter { $0.kind == .key }
            if let k = keys.last, !k.keyInfo.isEmpty {
                key = k.keyInfo
                canRegenerate = true
                steps.append("Kunci penanda tangan tertangkap di event Kunci — JWT baru bisa dibuat ulang dengan script (tombol di bawah).")
            } else {
                steps.append("JWT ini ditandatangani di luar jangkauan recorder (server-side, atau kuncinya tidak tertangkap) — tidak bisa dibuat ulang dari app; minta yang baru lewat login atau replay request penerbit.")
            }
        } else {
            steps.append("Pembuat token ini tidak tertangkap di rekaman — kemungkinan dibuat server-side (saat login) atau sebelum rekam dimulai.")
            steps.append("Cara dapat yang baru: replay request login/penerbit token yang terekam, atau login ulang di halaman.")
        }
        return TokenRecipe(title: title, steps: steps, canRegenerate: canRegenerate, key: key, algo: algo, messageTemplate: messageTemplate)
    }

    /// The request that issued a server-side token: the newest request
    /// whose response carried the token's name (JSON key or Set-Cookie),
    /// or whose URL looks like a login/token endpoint.
    static func issuingRequest(for token: TokenFinding, hostEvents: [ForensicEvent]) -> ForensicEvent? {
        let name = token.name.lowercased()
        if token.location.hasPrefix("Cookie") {
            if let m = hostEvents.last(where: { e in
                e.kind == .request && e.resHeaders.contains { $0.key.lowercased() == "set-cookie" && $0.value.lowercased().contains(name) }
            }) { return m }
        } else {
            let key = "\"" + token.name + "\""
            if let m = hostEvents.last(where: { $0.kind == .request && $0.resBody.contains(key) }) { return m }
        }
        let hints = ["login", "token", "auth", "oauth", "session", "signin", "sign-in"]
        return hostEvents.last(where: { event in event.kind == .request && hints.contains { hint in event.url.lowercased().contains(hint) } })
    }
}

// MARK: - Session state + recording control

extension BrowserSession {
    static let forensicEventCap = 500

    func appendForensic(body: [String: Any]) {
        let type = body["type"] as? String ?? "request"
        // Intercept & breakpoint work even when recording is off (they are
        // standalone tools); their events still land in the timeline.
        guard forensicRecording || type == "intercept" || type == "breakpoint" else { return }
        // Jeda (R2-9): tidak ada event baru yang ditambahkan, rekaman
        // yang sudah ada tidak dibersihkan. Intercept/breakpoint tetap
        // jalan karena itu perkakas interaktif, bukan rekaman.
        if forensicPaused && type != "intercept" && type != "breakpoint" { return }
        var event = ForensicEvent(
            kind: type == "hmac" ? .hmac : type == "key" ? .key : type == "hash" ? .hash : type == "ws" ? .ws : type == "dom" ? .dom : type == "track" ? .track : type == "sse" ? .sse : type == "eval" ? .eval : type == "wasm" ? .wasm : type == "webrtc" ? .webrtc : type == "drm" ? .drm : type == "sw" ? .sw : type == "idb" ? .idb : type == "perf" ? .perf : type == "permission" ? .permission : type == "console" ? .console : type == "storage" ? .storage : type == "intercept" || type == "breakpoint" ? .intercept : .request,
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
            direction: body["direction"] as? String ?? "",
            bpId: body["bpId"] as? String ?? "",
            finalURL: body["finalURL"] as? String ?? "",
            redirected: body["redirected"] as? Bool ?? false,
            drmKids: (body["kids"] as? [String]) ?? [],
            drmSystem: body["system"] as? String ?? "",
            drmSession: body["session"] as? String ?? "",
            challengeProto: body["challengeProto"] as? String ?? "",
            frame: body["frame"] as? String ?? "",
            videoState: body["videoState"] as? String ?? "")
        var companions: [ForensicEvent] = []
        if event.kind == .perf, let data = event.message.data(using: .utf8),
           let snap = try? JSONDecoder().decode(PerfSnapshot.self, from: data) {
            event.perf = snap
        }
        if event.kind == .request {
            let host = URL(string: event.url)?.host ?? "web"
            let hmacs = (forensicEvents[host] ?? []).filter { $0.kind == .hmac }
            event.tokens = WebForensics.findTokens(in: event, hmacEvents: hmacs)
            if event.url.contains(".m3u8"), let url = URL(string: event.url) {
                event.m3u8 = WebForensics.parseM3U8(body: event.resBody, url: url)
            }
            let lowerURL = event.url.lowercased()
            if lowerURL.contains("graphql") || event.reqBody.contains("operationName") || event.reqBody.contains("\"query\"") {
                event.isGraphQL = true
                event.gqlOperation = WebForensics.gqlOperationName(event.reqBody)
            }
            let ext = URL(string: event.url)?.pathExtension.lowercased() ?? ""
            event.isMedia = ["mp4", "mov", "m4v", "webm", "mkv", "ts", "m4a", "mp3"].contains(ext)
                || event.mimeType.lowercased().hasPrefix("video/")
                || event.mimeType.lowercased().hasPrefix("audio/")
            // API streaming yang butuh DRM: respons/body menyebut sistem
            // DRM atau URL server lisensi -> event DRM pendamping.
            let apiDRM = WebForensics.parseApiDRM(resBody: event.resBody, reqBody: event.reqBody)
            if !apiDRM.systems.isEmpty || !apiDRM.licenseURL.isEmpty {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, status: event.status, algo: "api", keyInfo: apiDRM.systems.first ?? "", message: "API streaming butuh DRM: " + (apiDRM.systems.isEmpty ? "sistem tidak disebut" : apiDRM.systems.joined(separator: " + ")) + (apiDRM.licenseURL.isEmpty ? "" : " · server lisensi " + apiDRM.licenseURL), drmSystem: apiDRM.systems.first ?? ""))
            }
        }
        let host = URL(string: event.url)?.host ?? "web"
        // DRM dari playlist: m3u8 terenkripsi -> event DRM sendiri supaya
        // muncul di filter DRM + Temuan penting.
        if let m = event.m3u8, !m.drm.isEmpty {
            let sys = m.drm.contains("FairPlay") ? "FairPlay" : m.drm.contains("Widevine") ? "Widevine" : m.drm.contains("PlayReady") ? "PlayReady" : ""
            companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, status: event.status, algo: "m3u8", keyInfo: sys, message: "Playlist m3u8 terenkripsi DRM: " + m.drm + (m.drmKeyURI.isEmpty ? "" : " · key " + m.drmKeyURI), drmSystem: sys))
        }
        // DRM audio saja / video saja: manifest audio terenkripsi tapi
        // video tidak (atau sebaliknya).
        if event.kind == .request, let m = event.m3u8, !m.drm.isEmpty {
            let lowerURL = event.url.lowercased()
            let isAudio = lowerURL.contains("audio") || lowerURL.contains("aac") || event.resBody.contains("TYPE=AUDIO")
            let isVideo = lowerURL.contains("video") || lowerURL.contains("avc") || lowerURL.contains("h264") || event.resBody.contains("TYPE=VIDEO")
            let bucketM3u8 = (forensicEvents[host] ?? []).filter { $0.kind == .request && $0.m3u8 != nil }
            if isAudio {
                let hasPlainVideo = bucketM3u8.contains { e in
                    let u = e.url.lowercased()
                    return (e.m3u8?.drm ?? "").isEmpty && (u.contains("video") || u.contains("avc") || u.contains("h264"))
                }
                let alreadyMarked = (forensicEvents[host] ?? []).contains { $0.kind == .drm && $0.algo == "audio-drm" }
                if hasPlainVideo && !alreadyMarked {
                    companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "audio-drm", keyInfo: m.drm, message: "Hanya AUDIO yang terenkripsi DRM — videonya tidak terenkripsi.", drmSystem: event.drmSystem))
                }
            } else if isVideo {
                let hasPlainAudio = bucketM3u8.contains { e in
                    let u = e.url.lowercased()
                    return (e.m3u8?.drm ?? "").isEmpty && (u.contains("audio") || u.contains("aac"))
                }
                let alreadyMarked = (forensicEvents[host] ?? []).contains { $0.kind == .drm && $0.algo == "video-drm" }
                if hasPlainAudio && !alreadyMarked {
                    companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "video-drm", keyInfo: m.drm, message: "Hanya VIDEO yang terenkripsi DRM — audionya tidak terenkripsi.", drmSystem: event.drmSystem))
                }
            }
        }
        // Kunci dipakai ulang di video lain (KID sama, URL halaman beda).
        if event.kind == .drm && !event.drmKids.isEmpty && ["cenc", "keysystem", "license", "license-response", "keystatus", "setMediaKeys", "hdcp"].contains(event.algo) {
            let bucketEvents = forensicEvents[host] ?? []
            for kid in event.drmKids {
                let urls = Set(bucketEvents.filter { $0.kind == .drm && $0.drmKids.contains(kid) }.map { $0.url } + [event.url])
                let alreadyMarked = bucketEvents.contains { $0.kind == .drm && $0.algo == "key-reuse" && $0.drmKids.contains(kid) }
                if urls.count >= 2 && !alreadyMarked {
                    companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "key-reuse", keyInfo: event.keyInfo, message: "KID " + kid + " dipakai ulang di " + String(urls.count) + " video berbeda di situs ini.", drmKids: [kid], drmSystem: event.drmSystem))
                }
            }
        }
        // DRM dari MPD DASH: ContentProtection + cenc:pssh.
        let lowerExt = URL(string: event.url)?.pathExtension.lowercased() ?? ""
        if event.kind == .request && (lowerExt == "mpd" || event.mimeType.lowercased().contains("dash")) {
            let mpd = WebForensics.parseMPD(event.resBody)
            if !mpd.systems.isEmpty {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, status: event.status, algo: "mpd", keyInfo: mpd.systems.first ?? "", message: "MPD DASH terproteksi DRM: " + mpd.systems.joined(separator: " + ") + (mpd.kids.isEmpty ? "" : " · KID " + mpd.kids.joined(separator: ", ")), hex: mpd.psshHex, drmKids: mpd.kids, drmSystem: mpd.systems.first ?? ""))
            }
        }
        // Sertifikat FairPlay (.cer/.der): dipakai player untuk membuat SPC.
        if event.kind == .request && (lowerExt == "cer" || lowerExt == "der" || event.mimeType.lowercased().contains("x-x509-ca-cert")) {
            companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, status: event.status, algo: "cert", keyInfo: "FairPlay", message: "Sertifikat FairPlay diunduh: " + event.url + " — dipakai player untuk membuat SPC (Server Playback Context) yang dikirim ke server kunci.", drmSystem: "FairPlay"))
        }
        // Rotasi kunci: KID baru yang belum pernah tercatat di host ini.
        if event.kind == .drm && !event.drmKids.isEmpty {
            let prevKids = Set((forensicEvents[host] ?? []).flatMap { $0.drmKids })
            let newKids = Set(event.drmKids).subtracting(prevKids)
            if !prevKids.isEmpty && !newKids.isEmpty {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "key-rotation", keyInfo: event.keyInfo, message: "Kunci berganti di tengah stream (rotasi): KID baru " + newKids.sorted().joined(separator: ", ") + " — sebelumnya: " + prevKids.sorted().joined(separator: ", "), drmKids: Array(newKids), drmSystem: event.drmSystem, drmSession: event.drmSession))
            }
        }
        // AES-128 HLS: ambil kunci segmennya (bisa dilihat — bukan CDM).
        if let m = event.m3u8, m.drm.hasPrefix("AES-128"), !m.drmKeyURI.isEmpty {
            let keyURL = URL(string: m.drmKeyURI, relativeTo: URL(string: event.url))?.absoluteString ?? m.drmKeyURI
            let alreadyFetched = (forensicEvents[host] ?? []).contains { $0.kind == .drm && $0.algo == "aes128-key" && $0.url == keyURL }
            if !alreadyFetched {
                let esc = keyURL.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
                DispatchQueue.main.async {
                    self.evaluateJS("window.__mjrForensicsFetchAESKey && window.__mjrForensicsFetchAESKey('" + esc + "')", completion: nil)
                }
            }
        }
        // Tautkan request server lisensi DRM: request dalam 10 detik
        // setelah event lisensi, yang POST atau URL-nya berbau lisensi.
        if event.kind == .request {
            let prior = forensicEvents[host] ?? []
            let hasRecentLicense = prior.contains { e in
                e.kind == .drm && e.algo == "license" && event.time.timeIntervalSince(e.time) >= 0 && event.time.timeIntervalSince(e.time) <= 10
            }
            if hasRecentLicense {
                let lower = event.url.lowercased()
                if event.method.uppercased() == "POST" || lower.contains("license") || lower.contains("licence") || lower.contains("widevine") || lower.contains("playready") || lower.contains("fairplay") || lower.contains("fps") || lower.contains("drm") || lower.contains("getkey") {
                    event.drmLicense = true
                }
            }
        }
        // Multi-DRM: satu video pakai dua sistem sekaligus.
        if event.kind == .drm {
            let systems = Set(((forensicEvents[host] ?? []).filter { $0.kind == .drm }.map { $0.drmSystem } + [event.drmSystem]).filter { !$0.isEmpty })
            let alreadyMarked = (forensicEvents[host] ?? []).contains { $0.kind == .drm && $0.algo == "multi-drm" }
            if systems.count >= 2 && !alreadyMarked {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "multi-drm", keyInfo: event.keyInfo, message: "Multi-DRM: video ini pakai " + systems.sorted().joined(separator: " + ") + " sekaligus.", drmSystem: event.drmSystem))
            }
        }
        // Klaim L1 palsu: Widevine/PlayReady HW_SECURE di iOS — iOS tidak
        // punya CDM hardware untuk sistem non-Apple.
        if event.kind == .drm && event.algo == "keysystem" && event.message.contains("HW_SECURE") && (event.keyInfo.contains("widevine") || event.keyInfo.contains("playready")) {
            let alreadyMarked = (forensicEvents[host] ?? []).contains { $0.kind == .drm && $0.algo == "fake-l1" }
            if !alreadyMarked {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "fake-l1", keyInfo: event.keyInfo, message: "Klaim L1 (hardware) untuk " + event.keyInfo + " di iOS — iOS tidak punya Widevine/PlayReady hardware; klaim ini kemungkinan hanya label konfigurasi situs, bukan kemampuan perangkat.", drmSystem: event.keyInfo))
            }
        }
        // HDCP downgrade: resolusi turun setelah HDCP bermasalah.
        if event.kind == .drm, let curRes = WebForensics.parseResolution(event.videoState) {
            let prevRes = (forensicEvents[host] ?? []).filter { $0.kind == .drm }.compactMap { WebForensics.parseResolution($0.videoState) }
            let maxPrev = prevRes.max(by: { $0.0 * $0.1 < $1.0 * $1.1 })
            let hdcpTrouble = (forensicEvents[host] ?? []).contains { e in
                (e.kind == .drm && e.algo == "hdcp" && !e.message.contains("usable")) || (e.kind == .drm && e.algo == "keystatus" && (e.message.lowercased().contains("output-restricted") || e.message.lowercased().contains("output-downscaled")))
            }
            let alreadyMarked = (forensicEvents[host] ?? []).contains { $0.kind == .drm && $0.algo == "hdcp-downgrade" }
            if let max = maxPrev, curRes.0 * curRes.1 < max.0 * max.1, hdcpTrouble, !alreadyMarked {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "hdcp-downgrade", keyInfo: event.keyInfo, message: "HDCP downgrade: resolusi turun dari \(max.0)x\(max.1) ke \(curRes.0)x\(curRes.1) setelah HDCP bermasalah — video sengaja diturunkan kualitasnya.", drmSystem: event.drmSystem))
            }
        }
        // PSSH dipakai ulang di situs lain (konten yang sama di-reupload).
        if event.kind == .drm && !event.drmKids.isEmpty && !event.hex.isEmpty {
            let db = WebForensics.loadDrmPssh()
            var otherHosts: [String] = []
            for (h, perHost) in db where h != host {
                if perHost.values.contains(where: { $0.hex == event.hex }) { otherHosts.append(h) }
            }
            let alreadyMarked = (forensicEvents[host] ?? []).contains { $0.kind == .drm && $0.algo == "pssh-reuse" && $0.hex == event.hex }
            if !otherHosts.isEmpty && !alreadyMarked {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "pssh-reuse", keyInfo: event.keyInfo, message: "PSSH ini juga dipakai di situs " + otherHosts.sorted().joined(separator: ", ") + " — kemungkinan konten yang sama di-reupload.", hex: event.hex, drmSystem: event.drmSystem))
            }
        }
        // Watermark sesi: ID sesi di URL manifest/lisensi.
        if event.kind == .request && (event.m3u8 != nil || event.drmLicense), let mark = WebForensics.sessionWatermark(in: event.url) {
            let alreadyMarked = (forensicEvents[host] ?? []).contains { $0.kind == .drm && $0.algo == "watermark" && $0.message.contains(mark) }
            if !alreadyMarked {
                companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "watermark", keyInfo: "Watermark sesi", message: "Stream ini mengandung ID sesi di URL (" + mark + ") — server bisa melacak siapa yang menonton."))
            }
        }
        // Geo-blocking: server lisensi menolak dengan pesan wilayah.
        if event.kind == .request && event.drmLicense && event.status >= 400 {
            let lower = event.resBody.lowercased()
            let keywords = ["region", "country", "geo-block", "not available in your", "blocked in your country", "wilayah", "negara"]
            if let hit = keywords.first(where: { lower.contains($0) }) {
                let alreadyMarked = (forensicEvents[host] ?? []).contains { $0.kind == .drm && $0.algo == "geo-block" }
                if !alreadyMarked {
                    let idx = lower.range(of: hit)?.lowerBound ?? lower.startIndex
                    let snippet = String(lower[idx...].prefix(120))
                    companions.append(ForensicEvent(kind: .drm, method: event.method, url: event.url, algo: "geo-block", keyInfo: event.keyInfo, message: "Server lisensi menolak (HTTP \(event.status)) — kemungkinan geo-blocking: \"" + snippet + "\""))
                }
            }
        }
        var bucket = forensicEvents[host] ?? []
        if bucket.count >= Self.forensicEventCap {
            let dropped = bucket.count - Self.forensicEventCap + 1
            bucket.removeFirst(dropped)
            forensicDroppedCount[host] = (forensicDroppedCount[host] ?? 0) + dropped
        }
        let keepEvent = !forensicDRMOnly || event.kind == .drm || event.m3u8 != nil || event.drmLicense || event.algo == "cert" || event.url.lowercased().contains("license")
        if keepEvent { bucket.append(event) }
        bucket.append(contentsOf: companions)
        forensicEvents[host] = bucket
        // Screenshot otomatis untuk event penting (item 45): lisensi DRM,
        // keystatus, ClearKey, API DRM, sertifikat, dan request lisensi.
        // Diambil dari webView aktif setelah event disimpan, lalu nama
        // file-nya ditulis kembali ke event yang sama (dicari lewat id).
        if forensicRecording && keepEvent {
            let important: Bool
            switch (event.kind, event.algo) {
            case (.drm, "license"), (.drm, "license-response"), (.drm, "keystatus"), (.drm, "clearkey-key"), (.drm, "api"), (.drm, "cert"):
                important = true
            default:
                important = event.kind == .request && event.drmLicense
            }
            if important {
                let eventID = event.id
                let shotHost = host
                DispatchQueue.main.async {
                    guard let webView = self.webViews[self.selectedID] else { return }
                    webView.takeSnapshot(with: nil) { image, _ in
                        guard let image = image, let data = image.pngData() else { return }
                        let dir = DownloadStore.downloadsDirectory().appendingPathComponent("Forensik-Shots")
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        let name = shotHost + "-" + String(Int(Date().timeIntervalSince1970)) + ".png"
                        let url = dir.appendingPathComponent(name)
                        try? data.write(to: url)
                        if var b = self.forensicEvents[shotHost], let idx = b.firstIndex(where: { $0.id == eventID }) {
                            b[idx].screenshot = name
                            self.forensicEvents[shotHost] = b
                        }
                    }
                }
            }
        }
        if event.kind == .drm && !event.drmKids.isEmpty && !event.hex.isEmpty {
            WebForensics.saveDrmPssh(host: host, kids: event.drmKids, hex: event.hex, system: event.drmSystem)
        }
        if type == "breakpoint" && !event.bpId.isEmpty {
            pendingBreakpoint = event
        }
    }

    func startForensicRecording() {
        // Fresh recording for THIS website only — other sites' recordings
        // are kept.
        let host = URL(string: selectedTab?.urlString ?? "")?.host ?? "web"
        forensicEvents[host] = []
        forensicStorageDiff = []
        forensicStartTime = Date()
        forensicRecording = true
        forensicPaused = false
        forensicDroppedCount[host] = 0
        ForensicCustodyLog.append(action: "start", host: host, session: "live", eventCount: 0)
        fetchStorageDump { [weak self] cookies, local, session in
            DispatchQueue.main.async { self?.forensicStorageBefore = (cookies, local, session) }
        }
        evaluateJS(WebForensics.recordFlagOn, completion: nil)
        applyInterceptRules()
    }

    func stopForensicRecording() {
        evaluateJS(WebForensics.recordFlagOff, completion: nil)
        forensicRecording = false
        forensicPaused = false
        // Arsipkan rekaman berjalan sebagai sesi bernama (item 10, memori saja).
        let host = URL(string: selectedTab?.urlString ?? "")?.host ?? "web"
        let events = forensicEvents[host] ?? []
        if !events.isEmpty {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm"
            let name = "Sesi " + f.string(from: forensicStartTime ?? Date())
            forensicSessions[host, default: []].append(ForensicSession(name: name, host: host, startedAt: forensicStartTime ?? Date(), events: events))
            ForensicCustodyLog.append(action: "stop", host: host, session: name, eventCount: events.count)
        }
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

    /// Jeda rekaman (R2-9): hook dimatikan, event yang sudah ada dipertahankan.
    func pauseForensicRecording() {
        guard forensicRecording, !forensicPaused else { return }
        forensicPaused = true
        evaluateJS(WebForensics.recordFlagOff, completion: nil)
        let host = URL(string: selectedTab?.urlString ?? "")?.host ?? "web"
        ForensicCustodyLog.append(action: "pause", host: host, session: "live", eventCount: forensicEvents[host]?.count ?? 0)
    }

    /// Lanjutkan rekaman yang dijeda — sesi yang sama, tanpa menghapus event.
    func resumeForensicRecording() {
        guard forensicRecording, forensicPaused else { return }
        forensicPaused = false
        evaluateJS(WebForensics.recordFlagOn, completion: nil)
        applyInterceptRules()
        let host = URL(string: selectedTab?.urlString ?? "")?.host ?? "web"
        ForensicCustodyLog.append(action: "resume", host: host, session: "live", eventCount: forensicEvents[host]?.count ?? 0)
    }

    func reapplyForensicsFlag(to webView: WKWebView) {
        // Rekam-otomatis (item 9): navigasi tab aktif ke host yang cocok
        // rule memulai rekaman sendiri dengan pengaturan yang sedang aktif.
        if !forensicRecording, let host = webView.url?.host,
           URL(string: selectedTab?.urlString ?? "")?.host == host,
           autoRecordRules.contains(where: { $0.enabled && host.contains($0.host) }) {
            startForensicRecording()
            return
        }
        guard forensicRecording, !forensicPaused else { return }
        webView.evaluateJavaScript(WebForensics.recordFlagOn, completionHandler: nil)
        applyInterceptRules()
    }

    // MARK: - v1.0.98: intercept & breakpoint rules

    static var interceptRulesFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("mjr-intercept-rules.json")
    }

    func loadInterceptRules() {
        guard let data = try? Data(contentsOf: Self.interceptRulesFileURL),
              let rules = try? JSONDecoder().decode([InterceptRule].self, from: data) else { return }
        interceptRules = rules
    }

    func saveInterceptRules() {
        guard let data = try? JSONEncoder().encode(interceptRules) else { return }
        try? data.write(to: Self.interceptRulesFileURL, options: .atomic)
    }

    /// Pushes the rules + master switch to the current page (and re-pushes
    /// after every navigation via reapplyForensicsFlag).
    static var autoRecordRulesFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("mjr-autorecord-rules.json")
    }

    func loadAutoRecordRules() {
        guard let data = try? Data(contentsOf: Self.autoRecordRulesFileURL),
              let rules = try? JSONDecoder().decode([AutoRecordRule].self, from: data) else { return }
        autoRecordRules = rules
    }

    func saveAutoRecordRules() {
        guard let data = try? JSONEncoder().encode(autoRecordRules) else { return }
        try? data.write(to: Self.autoRecordRulesFileURL, options: .atomic)
    }

    func deleteForensicSession(host: String, id: UUID) {
        guard var list = forensicSessions[host],
              let idx = list.firstIndex(where: { $0.id == id }) else { return }
        let removed = list.remove(at: idx)
        forensicSessions[host] = list
        ForensicCustodyLog.append(action: "delete", host: host, session: removed.name, eventCount: removed.events.count)
    }

    /// Tandai / beri catatan pada satu event (R2-8). Ditandai + catatan
    /// tidak ikut perbandingan diff, tapi ikut ekspor JSON/HTML.
    func annotateForensicEvent(id: UUID, host: String, flagged: Bool, note: String) {
        guard var bucket = forensicEvents[host],
              let idx = bucket.firstIndex(where: { $0.id == id }) else { return }
        bucket[idx].flagged = flagged
        bucket[idx].note = note
        forensicEvents[host] = bucket
    }

    func importHARSession(data: Data, name: String) {
        let events = WebForensics.eventsFromHAR(data)
        guard !events.isEmpty else { return }
        let host = URL(string: events.first?.url ?? "")?.host ?? "impor-har"
        let session = ForensicSession(name: name, host: host, startedAt: Date(), events: events, imported: true)
        forensicSessions[host, default: []].append(session)
        if forensicEvents[host] == nil { forensicEvents[host] = [] }
        ForensicCustodyLog.append(action: "import", host: host, session: name, eventCount: events.count)
    }

    func applyInterceptRules() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(interceptRules),
              let json = String(data: data, encoding: .utf8) else { return }
        let script = "window.__mjrInterceptRules = " + json + "; window.__mjrInterceptOn = " + (interceptEnabled ? "true" : "false") + ";"
        evaluateJS(script, completion: nil)
    }

    /// Resolves a paused breakpoint: "continue" (optionally with edited
    /// URL / headers / body) or "cancel" (the request fails as aborted).
    func resolveBreakpoint(_ event: ForensicEvent, action: String, newURL: String?, newHeaders: [String: String]?, newBody: String?, changedHeaders: [String: String]? = nil) {
        pendingBreakpoint = nil
        var args: [Any] = [event.bpId, action]
        args.append(newURL ?? NSNull())
        args.append(newHeaders ?? NSNull())
        args.append(newBody ?? NSNull())
        args.append(changedHeaders ?? NSNull())
        guard let data = try? JSONSerialization.data(withJSONObject: args),
              let json = String(data: data, encoding: .utf8) else { return }
        evaluateJS("if (window.__mjrBreakpointResolve) window.__mjrBreakpointResolve.apply(null, " + json + ");", completion: nil)
    }

    /// Downloads every script the page loads (external + inline) and scans
    /// them for hardcoded secrets. Uses the page's cookies so protected
    /// scripts come along too.
    func scanPageSecrets(completion: @escaping ([SecretFinding]) -> Void) {
        let collect = "(function(){ var urls=[]; document.querySelectorAll('script[src]').forEach(function(s){ urls.push(s.src); }); var inline=[]; document.querySelectorAll('script:not([src])').forEach(function(s){ inline.push(s.textContent || ''); }); return JSON.stringify({urls: urls, inline: inline}); })();"
        evaluateJS(collect) { [weak self] result, _ in
            guard let self = self, let json = result as? String,
                  let data = json.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let urls = (obj["urls"] as? [String] ?? []).compactMap { URL(string: $0) }
            let inline = obj["inline"] as? [String] ?? []
            let webView = self.webViews[self.selectedID]
            webView?.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                Task.detached {
                    var findings: [SecretFinding] = []
                    for (i, code) in inline.enumerated() {
                        findings += SecretScanner.scan(text: code, file: "inline #" + String(i + 1))
                    }
                    let session = URLSession(configuration: .default)
                    for url in urls {
                        var req = URLRequest(url: url, timeoutInterval: 30)
                        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
                        let matching = cookies.filter { c in
                            guard let host = url.host else { return false }
                            return host == c.domain || host.hasSuffix(c.domain) || c.domain.hasSuffix(host)
                        }
                        if !matching.isEmpty {
                            req.setValue(matching.map { $0.name + "=" + $0.value }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
                        }
                        if let (data, _) = try? await session.data(for: req),
                           let text = String(data: data, encoding: .utf8) {
                            findings += SecretScanner.scan(text: text, file: url.lastPathComponent)
                        }
                    }
                    let done = findings
                    DispatchQueue.main.async { completion(done) }
                }
            }
        }
    }

    func scanPageSinks(completion: @escaping ([SinkFinding]) -> Void) {
        let collect = "(function(){ var urls=[]; document.querySelectorAll('script[src]').forEach(function(s){ urls.push(s.src); }); var inline=[]; document.querySelectorAll('script:not([src])').forEach(function(s){ inline.push(s.textContent || ''); }); return JSON.stringify({urls: urls, inline: inline}); })();"
        evaluateJS(collect) { [weak self] result, _ in
            guard let self = self, let json = result as? String,
                  let data = json.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let urls = (obj["urls"] as? [String] ?? []).compactMap { URL(string: $0) }
            let inline = obj["inline"] as? [String] ?? []
            let webView = self.webViews[self.selectedID]
            webView?.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                Task.detached {
                    var findings: [SinkFinding] = []
                    for (i, code) in inline.enumerated() {
                        findings += SinkScanner.scan(text: code, file: "inline #" + String(i + 1))
                    }
                    let session = URLSession(configuration: .default)
                    for url in urls {
                        var req = URLRequest(url: url, timeoutInterval: 30)
                        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
                        let matching = cookies.filter { c in
                            guard let host = url.host else { return false }
                            return host == c.domain || host.hasSuffix(c.domain) || c.domain.hasSuffix(host)
                        }
                        if !matching.isEmpty {
                            req.setValue(matching.map { $0.name + "=" + $0.value }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
                        }
                        if let (data, _) = try? await session.data(for: req),
                           let text = String(data: data, encoding: .utf8) {
                            findings += SinkScanner.scan(text: text, file: url.lastPathComponent)
                        }
                    }
                    let done = findings
                    DispatchQueue.main.async { completion(done) }
                }
            }
        }
    }

    func exportStorage(completion: @escaping (URL?) -> Void) {
        let host = URL(string: selectedTab?.urlString ?? "")?.host ?? "web"
        fetchStorageDump { cookies, local, session in
            DispatchQueue.main.async {
                completion(StorageExporter.export(cookies: cookies, local: local, session: session, host: host))
            }
        }
    }

    /// Hasil Pindai DRM sekali tap (v1.0.100): video di halaman +
    /// dukungan sistem DRM perangkat ini.
    struct DrmScanResult: Codable {
        struct Video: Codable {
            var src: String = ""
            var hasMediaKeys: Bool = false
            var keySystem: String = ""
        }
        var videos: [Video] = []
        var support: [String: Bool] = [:]
    }

    /// Jalankan `window.__mjrForensicsScanDRM()` di halaman: daftar
    /// <video>/<audio> + probe 4 sistem DRM. Probe-nya ditekan
    /// posting-nya oleh hook (flag __mjrDRMProbe) supaya tidak
    /// mengotori rekaman.
    func scanPageDRM(completion: @escaping (DrmScanResult?) -> Void) {
        evaluateJS("window.__mjrForensicsScanDRM ? window.__mjrForensicsScanDRM() : '{\"videos\":[],\"support\":{}}'") { result, _ in
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode(DrmScanResult.self, from: data) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            DispatchQueue.main.async { completion(parsed) }
        }
    }
    /// Nilai sidik jari mentah dari halaman (v1.0.100, item 41): hash
    /// canvas, renderer WebGL asli, font yang terdeteksi, dan info
    /// perangkat — nilai mentah, bukan cuma deteksi pemakaian API.
    struct FingerprintResult: Codable {
        var userAgent: String = ""
        var language: String = ""
        var languages: String = ""
        var platform: String = ""
        var screen: String = ""
        var timezone: String = ""
        var timezoneOffset: Int = 0
        var canvasHash: String = ""
        var canvasSample: String = ""
        var webglRenderer: String = ""
        var webglVendor: String = ""
        var fonts: String = ""
        var hardwareConcurrency: Int = 0
        var deviceMemory: Double = 0
    }

    /// Jalankan `window.__mjrForensicsFingerprint()` di halaman: hitung
    /// hash canvas, baca renderer WebGL, dan deteksi font yang terpasang.
    func scanFingerprint(completion: @escaping (FingerprintResult?) -> Void) {
        evaluateJS("window.__mjrForensicsFingerprint ? window.__mjrForensicsFingerprint() : '{}'") { result, _ in
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode(FingerprintResult.self, from: data) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            DispatchQueue.main.async { completion(parsed) }
        }
    }
    /// Hasil pindai konfigurasi EME di skrip halaman (v1.0.100, item 10).
    struct EmeScanResult: Codable {
        struct Finding: Codable {
            var system: String = ""
            var source: String = ""
            var snippet: String = ""
        }
        var found: [Finding] = []
    }

    /// Jalankan `window.__mjrForensicsScanEME()` di halaman: cari jejak
    /// EME (requestMediaKeySystemAccess, keySystem, skd://, ...) di skrip
    /// inline + HTML halaman.
    func scanPageEME(completion: @escaping (EmeScanResult?) -> Void) {
        evaluateJS("window.__mjrForensicsScanEME ? window.__mjrForensicsScanEME() : '{\"found\":[]}'") { result, _ in
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode(EmeScanResult.self, from: data) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            DispatchQueue.main.async { completion(parsed) }
        }
    }    /// Pindai konfigurasi EME di skrip service worker (item 25): ambil
    /// scriptURL tiap registrasi, unduh dengan cookie halaman, cari
    /// jejak EME yang sama seperti pindai skrip inline.
    func scanServiceWorkerEME(completion: @escaping ([EmeScanResult.Finding]) -> Void) {
        let collect = "(function(){ if (!navigator.serviceWorker || !navigator.serviceWorker.getRegistrations) return Promise.resolve('[]'); return navigator.serviceWorker.getRegistrations().then(function(rs){ return JSON.stringify(rs.map(function(r){ var s = r.active || r.installing || r.waiting; return s ? s.scriptURL : ''; }).filter(function(u){ return !!u; })); }); })();"
        evaluateJS(collect) { [weak self] result, _ in
            guard let self = self, let json = result as? String,
                  let data = json.data(using: .utf8),
                  let urls = try? JSONDecoder().decode([String].self, from: data), !urls.isEmpty else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let webView = self.webViews[self.selectedID]
            webView?.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                Task.detached {
                    var findings: [EmeScanResult.Finding] = []
                    let keys = ["requestMediaKeySystemAccess", "com.widevine.alpha", "com.apple.fps", "com.microsoft.playready", "org.w3.clearkey", "createMediaKeys", "generateRequest", "setMediaKeys", "skd://"]
                    let session = URLSession(configuration: .default)
                    for urlString in urls {
                        guard let url = URL(string: urlString) else { continue }
                        var req = URLRequest(url: url, timeoutInterval: 30)
                        let matching = cookies.filter { c in
                            guard let host = url.host else { return false }
                            return host == c.domain || host.hasSuffix(c.domain) || c.domain.hasSuffix(host)
                        }
                        if !matching.isEmpty {
                            req.setValue(matching.map { $0.name + "=" + $0.value }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
                        }
                        guard let (data, _) = try? await session.data(for: req),
                              let text = String(data: data, encoding: .utf8) else { continue }
                        for key in keys {
                            if let range = text.range(of: key) {
                                let lo = text.index(range.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
                                let hi = text.index(range.upperBound, offsetBy: 120, limitedBy: text.endIndex) ?? text.endIndex
                                let snippet = String(text[lo..<hi]).components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
                                findings.append(EmeScanResult.Finding(system: key, source: "service worker: " + url.lastPathComponent, snippet: snippet))
                                if findings.count >= 10 { break }
                            }
                        }
                        if findings.count >= 10 { break }
                    }
                    let done = findings
                    DispatchQueue.main.async { completion(done) }
                }
            }
        }
    }    // MARK: - v1.0.97: baseline diff + laporan HTML

    static func forensicBaselineURL(host: String) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("mjr-forensic-baseline-" + host.replacingOccurrences(of: ".", with: "-") + ".json")
    }

    func saveForensicBaseline(host: String) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(forensicEvents[host] ?? []) else { return }
        try? data.write(to: Self.forensicBaselineURL(host: host), options: .atomic)
    }

    func loadForensicBaseline(host: String) -> [ForensicEvent]? {
        guard let data = try? Data(contentsOf: Self.forensicBaselineURL(host: host)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([ForensicEvent].self, from: data)
    }

    func hasForensicBaseline(host: String) -> Bool {
        FileManager.default.fileExists(atPath: Self.forensicBaselineURL(host: host).path)
    }

    func exportForensicsHTML(host: String) -> URL? {
        let events = forensicEvents[host] ?? []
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
            let recipe = WebForensics.buildRecipe(token: t, hostEvents: events)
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
            for d in WebForensics.diagnoseDRM(hostEvents: events) { html += "<br><b>Diagnosis (" + d.level + "):</b> " + esc(d.text) }
            html += "<br>Batas jujur: kunci konten tidak pernah terlihat — kunci itu hidup di dalam CDM (modul DRM browser) dan respons lisensi hanya diteruskan ke CDM. Yang tercatat: sistemnya (Widevine/FairPlay/PlayReady), initData/pssh (berisi KID), URL server lisensi (lewat request fetch/XHR setelah event lisensi), dan status kunci (usable/expired/dibatasi).</div>"
        }
        if !setCookies.isEmpty {
            html += "<h2>Cookie yang diberi halaman</h2><ul>"
            for c in Array(Set(setCookies)).sorted() { html += "<li><code>" + esc(String(c.prefix(200))) + "</code></li>" }
            html += "</ul>"
        }
        if !forensicStorageDiff.isEmpty {
            html += "<h2>Perubahan storage selama rekaman</h2><ul>"
            for line in forensicStorageDiff { html += "<li>" + esc(line) + "</li>" }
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
        let url = DownloadStore.downloadsDirectory().appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: DownloadStore.downloadsDirectory(), withIntermediateDirectories: true)
            try Data(html.utf8).write(to: url)
            ForensicCustodyLog.append(action: "export", host: host, session: "live", eventCount: events.count)
            return url
        } catch { return nil }
    }

    func exportForensics(host: String) -> URL? {
        struct Report: Codable {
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
            events: forensicEvents[host] ?? [],
            storageDiff: forensicStorageDiff)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(report) else { return nil }
        let hostDash = host.replacingOccurrences(of: ".", with: "-")
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        let stamp = f.string(from: Date())
        let name = "Forensik-" + hostDash + "-" + stamp + ".json"
        let url = DownloadStore.downloadsDirectory().appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: DownloadStore.downloadsDirectory(), withIntermediateDirectories: true)
            try data.write(to: url)
            ForensicCustodyLog.append(action: "export", host: host, session: "live", eventCount: report.events.count)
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
    @State private var search = ""
    @State private var diff: ForensicDiff?
    @State private var showDiff = false
    @State private var replayEvent: ForensicEvent?
    @State private var selectedHost: String? = nil
    @State private var showingIntercept = false
    @State private var showingCallGraph = false
    @State private var showingSecrets = false
    @State private var scanningSecrets = false
    @State private var secretFindings: [SecretFinding] = []
    @State private var showingTrackerMap = false
    @State private var showingFingerprint = false
    @State private var showingDomDiff = false
    @State private var showingSinkScan = false
    @State private var scanningSinks = false
    @State private var sinkFindings: [SinkFinding] = []
    @State private var showingDrmScan = false
    @State private var scanningDrm = false
    @State private var drmScan: BrowserSession.DrmScanResult?
    @State private var emeScan: BrowserSession.EmeScanResult?
    @State private var swEmeScan: [BrowserSession.EmeScanResult.Finding] = []
    @State private var showingDrmTimeline = false
    @State private var allReqScriptURLs: [URL] = []
    @State private var showAllReqShare = false
    @State private var waterfallEvent: ForensicEvent?
    @State private var showingThirdParty = false
    @State private var showingCompare = false
    @State private var showingSeqReplay = false
    @State private var showingStats = false
    /// v1.2.52: mode Daftar/Linimasa (item 6), filter lanjutan + cakupan
    /// pencarian lintas-host (R2-7), dan sheet fitur baru.
    @State private var viewMode = "Daftar"
    @State private var statusClass = "Semua"
    @State private var methodFilter = "Semua"
    @State private var minDurationMs = 0
    @State private var searchScope = "Host ini"
    @State private var showingSessions = false
    @State private var showingAutoRecord = false
    @State private var showingCustody = false
    @State private var showingCompareEvents = false
    @State private var showingAISummary = false
    @State private var showingHARImport = false

    /// Websites that have recordings, most events first.
    private var hosts: [String] {
        session.forensicEvents.keys.sorted { (session.forensicEvents[$0]?.count ?? 0) > (session.forensicEvents[$1]?.count ?? 0) }
    }

    /// The website currently shown. Defaults to the current tab's host when
    /// it has a recording, else the biggest recording.
    private var activeHost: String {
        if let h = selectedHost, session.forensicEvents[h] != nil { return h }
        let current = URL(string: session.selectedTab?.urlString ?? "")?.host
        if let c = current, session.forensicEvents[c] != nil { return c }
        return hosts.first ?? current ?? "web"
    }

    /// Events of the selected website only.
    private var hostEvents: [ForensicEvent] {
        session.forensicEvents[activeHost] ?? []
    }

    private var filters: [String] { ["Semua", "Request", "Token", "HMAC", "Media", "WebSocket", "EventSource", "DOM", "Pelacak", "Cookie", "Kunci", "Eval", "WASM", "Intercept", "WebRTC", "SW/Cache", "IndexedDB", "Waterfall", "DRM", "GraphQL", "Izin", "Console", "Penyimpanan", "Ditandai"] }

    private var endpoints: [ApiEndpoint] {
        EndpointExtractor.extract(from: hostEvents, pageHost: activeHost)
    }

    private var methodsInEvents: [String] {
        ["Semua"] + Array(Set(searchBase.map { $0.method.uppercased() }.filter { !$0.isEmpty })).sorted()
    }

    /// Dasar pencarian: host aktif saja, atau semua host (R2-7).
    private var searchBase: [ForensicEvent] {
        if searchScope == "Semua host" {
            return session.forensicEvents.values.flatMap { $0 }.sorted { $0.time < $1.time }
        }
        return hostEvents
    }

    private var filtered: [ForensicEvent] {
        var list: [ForensicEvent]
        if viewMode == "Linimasa" {
            // Linimasa: semua jenis digabung per waktu; filter jenis
            // tidak dipakai, pencarian + filter lanjutan tetap berlaku.
            list = searchBase
        } else {
            switch filter {
            case "Request": list = searchBase.filter { $0.kind == .request }
            case "Token": list = searchBase.filter { !$0.tokens.isEmpty }
            case "HMAC": list = searchBase.filter { $0.kind == .hmac }
            case "Media": list = searchBase.filter { $0.isMedia || $0.m3u8 != nil }
            case "WebSocket": list = searchBase.filter { $0.kind == .ws }
            case "EventSource": list = searchBase.filter { $0.kind == .sse }
            case "DOM": list = searchBase.filter { $0.kind == .dom }
            case "Pelacak": list = searchBase.filter { $0.kind == .track }
            case "Cookie": list = searchBase.filter { e in
                e.kind == .request && (e.resHeaders.keys.contains { $0.lowercased() == "set-cookie" } || e.reqHeaders.keys.contains { $0.lowercased() == "cookie" })
            }
            case "Kunci": list = searchBase.filter { $0.kind == .key || $0.kind == .hash }
            case "Eval": list = searchBase.filter { $0.kind == .eval }
            case "WASM": list = searchBase.filter { $0.kind == .wasm }
            case "Intercept": list = searchBase.filter { $0.kind == .intercept }
            case "WebRTC": list = searchBase.filter { $0.kind == .webrtc }
            case "SW/Cache": list = searchBase.filter { $0.kind == .sw }
            case "IndexedDB": list = searchBase.filter { $0.kind == .idb }
            case "Waterfall": list = searchBase.filter { $0.kind == .perf }
            case "DRM": list = searchBase.filter { $0.kind == .drm }
            case "GraphQL": list = searchBase.filter { $0.isGraphQL }
            case "Izin": list = searchBase.filter { $0.kind == .permission }
            case "Console": list = searchBase.filter { $0.kind == .console }
            case "Penyimpanan": list = searchBase.filter { $0.kind == .storage }
            case "Ditandai": list = searchBase.filter { $0.flagged }
            default: list = searchBase
            }
        }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            list = list.filter { e in
                e.url.lowercased().contains(q) || e.method.lowercased().contains(q) || e.message.lowercased().contains(q)
                || e.hex.lowercased().contains(q) || e.keyInfo.lowercased().contains(q) || e.stack.lowercased().contains(q)
                || e.reqBody.lowercased().contains(q) || e.resBody.lowercased().contains(q)
                || e.direction.lowercased().contains(q)
                || e.tokens.contains { $0.value.lowercased().contains(q) || $0.name.lowercased().contains(q) }
            }
        }
        // Filter lanjutan (R2-7): kelas status, method, durasi minimum.
        if statusClass != "Semua", let cls = Int(statusClass.prefix(1)) {
            list = list.filter { $0.status / 100 == cls }
        }
        if methodFilter != "Semua" {
            list = list.filter { $0.method.uppercased() == methodFilter }
        }
        if minDurationMs > 0 {
            list = list.filter { $0.durationMs >= minDurationMs }
        }
        if viewMode == "Linimasa" { list.sort { $0.time < $1.time } }
        return list
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    if session.forensicRecording {
                        Label(session.forensicPaused ? "Jeda — event tidak ditambah" : "Merekam…", systemImage: session.forensicPaused ? "pause.circle.fill" : "record.circle.fill")
                            .foregroundStyle(session.forensicPaused ? .orange : .red)
                    } else {
                        Label(hostEvents.isEmpty ? "Belum merekam" : "Rekaman berhenti", systemImage: "record.circle")
                            .foregroundStyle(.secondary)
                    }
                    Text("\(hostEvents.count) event")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if session.forensicRecording {
                        Button(session.forensicPaused ? "Lanjut" : "Jeda") {
                            if session.forensicPaused { session.resumeForensicRecording() } else { session.pauseForensicRecording() }
                        }
                        .buttonStyle(.bordered)
                    }
                    Button(session.forensicRecording ? "Berhenti" : "Mulai Rekam") {
                        if session.forensicRecording { session.stopForensicRecording() } else { session.startForensicRecording() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
                if let dropped = session.forensicDroppedCount[activeHost], dropped > 0 {
                    Text("\(dropped) event lama terbuang karena batas \(BrowserSession.forensicEventCap) event. Penghitung jujur — tidak ada event palsu yang dibuat.")
                        .font(.caption2).foregroundStyle(.orange)
                        .padding(.horizontal)
                        .padding(.bottom, 4)
                }
                Toggle("Rekam DRM saja (hemat memori)", isOn: $session.forensicDRMOnly)
                    .font(.caption)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                if !hosts.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(hosts, id: \.self) { h in
                                Button(h + " (\(session.forensicEvents[h]?.count ?? 0))") { selectedHost = h }
                                    .buttonStyle(.bordered)
                                    .tint(activeHost == h ? .accentColor : .secondary)
                            }
                        }
                        .padding(.horizontal)
                    }
                    .padding(.bottom, 8)
                }
                DisclosureGroup("Cara kerja & alur ekspor") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("1. Halaman web jalan di browser ini. Skrip perekam yang dipasang di awal dokumen menangkap fetch/XHR, WebSocket, EventSource, crypto (HMAC/kunci), DOM, dan API pelacak.").font(.caption2)
                        Text("2. Setiap tangkapan dikirim lewat bridge webkit ke kode native, dianalisis (token/JWT/HMAC/m3u8), lalu disimpan per website — rekaman tiap situs terpisah di sini.").font(.caption2)
                        Text("3. Ketuk Berhenti: app membandingkan storage (cookie/local/session) sebelum dan sesudah rekaman.").font(.caption2)
                        Text("4. Ketuk Ekspor (JSON/HTML/storage): app menulis file ke folder Downloads di dalam app.").font(.caption2)
                        Text("5. File-nya ada di tab Files → Downloads; tombol Bagikan mengirimnya ke Files iPhone atau app lain.").font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                }
                .font(.caption)
                .padding(.horizontal)
                .padding(.bottom, 8)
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
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.caption)
                    TextField("Cari di semua rekaman (URL, token, header, body…)", text: $search)
                        .autocapitalization(.none).autocorrectionDisabled()
                        .font(.subheadline)
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 9))
                .padding(.horizontal)
                .padding(.bottom, 8)
                HStack(spacing: 8) {
                    Picker("Tampilan", selection: $viewMode) {
                        Text("Daftar").tag("Daftar")
                        Text("Linimasa").tag("Linimasa")
                    }
                    .pickerStyle(.segmented)
                    Picker("Cakupan", selection: $searchScope) {
                        Text("Host ini").tag("Host ini")
                        Text("Semua host").tag("Semua host")
                    }
                    .pickerStyle(.menu)
                }
                .padding(.horizontal)
                .padding(.bottom, 6)
                HStack(spacing: 8) {
                    Picker("Status", selection: $statusClass) {
                        ForEach(["Semua", "2xx", "3xx", "4xx", "5xx"], id: \.self) { Text($0).tag($0) }
                    }
                    .pickerStyle(.menu)
                    Picker("Method", selection: $methodFilter) {
                        ForEach(methodsInEvents, id: \.self) { Text($0).tag($0) }
                    }
                    .pickerStyle(.menu)
                    Picker("Durasi", selection: $minDurationMs) {
                        Text("Semua durasi").tag(0)
                        Text("≥ 100 ms").tag(100)
                        Text("≥ 500 ms").tag(500)
                        Text("≥ 1 dtk").tag(1000)
                    }
                    .pickerStyle(.menu)
                    Spacer()
                }
                .font(.caption)
                .padding(.horizontal)
                .padding(.bottom, 8)
                if viewMode == "Daftar" {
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
                } else {
                    Text("Linimasa: semua jenis event digabung urut waktu; filter jenis tidak dipakai, pencarian + filter lanjutan tetap berlaku.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        Button("Intercept & Breakpoint") { showingIntercept = true }
                            .buttonStyle(.bordered)
                        Button("Peta Panggilan") { showingCallGraph = true }
                            .buttonStyle(.bordered)
                        Button(scanningSecrets ? "Memindai…" : "Pindai Secret di JS") {
                            scanningSecrets = true
                            session.scanPageSecrets { found in
                                secretFindings = found
                                scanningSecrets = false
                                showingSecrets = true
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(scanningSecrets)
                        Button(scanningDrm ? "Memindai…" : "Pindai DRM") {
                            scanningDrm = true
                            session.scanPageDRM { result in
                                drmScan = result
                                session.scanPageEME { eme in
                                    emeScan = eme
                                    session.scanServiceWorkerEME { sw in
                                        swEmeScan = sw
                                        scanningDrm = false
                                        showingDrmScan = true
                                    }
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(scanningDrm)
                    }
                    .padding(.horizontal)
                }
                .padding(.bottom, 8)
                if hostEvents.isEmpty {
                    Spacer()
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass.circle").font(.largeTitle).foregroundStyle(.secondary)
                        Text("Ketuk Mulai Rekam, lalu pakai halaman seperti biasa: buka link, login, putar video.")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 32)
                        Text("Semua request, token, HMAC, playlist m3u8, dan pemakaian DRM dari website ini akan dicatat di sini — terpisah dari website lain.")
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
                                        Button("Script unduh") {
                                            let (sh, php) = DownloadScriptBuilder.scripts(for: ep.baseURL, headers: [:])
                                            let f = DateFormatter()
                                            f.dateFormat = "yyyyMMdd-HHmm"
                                            let stamp = f.string(from: Date())
                                            let dir = DownloadStore.downloadsDirectory()
                                            let shURL = dir.appendingPathComponent("download-" + stamp + ".sh")
                                            let phpURL = dir.appendingPathComponent("download-" + stamp + ".php")
                                            try? sh.write(to: shURL, atomically: true, encoding: .utf8)
                                            try? php.write(to: phpURL, atomically: true, encoding: .utf8)
                                            exportURL = shURL
                                            showShare = true
                                        }
                                        .buttonStyle(.bordered)
                                        .font(.caption)
                                    }
                                }
                            }
                        }
                        Section {
                            HStack(spacing: 12) {
                                Button("Ekspor Postman") {
                                    let text = PostmanCollectionBuilder.collection(from: endpoints, host: activeHost)
                                    let f = DateFormatter()
                                    f.dateFormat = "yyyyMMdd-HHmm"
                                    let url = DownloadStore.downloadsDirectory().appendingPathComponent("Postman-" + activeHost + "-" + f.string(from: Date()) + ".json")
                                    try? text.write(to: url, atomically: true, encoding: .utf8)
                                    exportURL = url
                                    showShare = true
                                }
                                Button("Ekspor OpenAPI") {
                                    let text = OpenAPIBuilder.spec(from: endpoints, host: activeHost)
                                    let f = DateFormatter()
                                    f.dateFormat = "yyyyMMdd-HHmm"
                                    let url = DownloadStore.downloadsDirectory().appendingPathComponent("OpenAPI-" + activeHost + "-" + f.string(from: Date()) + ".json")
                                    try? text.write(to: url, atomically: true, encoding: .utf8)
                                    exportURL = url
                                    showShare = true
                                }
                                Button("Generate userscript") {
                                    let text = UserscriptGenerator.script(host: activeHost, events: hostEvents)
                                    let f = DateFormatter()
                                    f.dateFormat = "yyyyMMdd-HHmm"
                                    let url = DownloadStore.downloadsDirectory().appendingPathComponent("replay-" + activeHost + "-" + f.string(from: Date()) + ".user.js")
                                    try? text.write(to: url, atomically: true, encoding: .utf8)
                                    exportURL = url
                                    showShare = true
                                }
                            }
                            .font(.caption)
                            HStack(spacing: 12) {
                                Button("Ekspor Insomnia") {
                                    let text = InsomniaBuilder.export(events: hostEvents, host: activeHost)
                                    let f = DateFormatter()
                                    f.dateFormat = "yyyyMMdd-HHmm"
                                    let url = DownloadStore.downloadsDirectory().appendingPathComponent("Insomnia-" + activeHost + "-" + f.string(from: Date()) + ".json")
                                    try? text.write(to: url, atomically: true, encoding: .utf8)
                                    exportURL = url
                                    showShare = true
                                }
                                Button("Ekspor Burp") {
                                    let text = BurpBuilder.export(events: hostEvents, host: activeHost)
                                    let f = DateFormatter()
                                    f.dateFormat = "yyyyMMdd-HHmm"
                                    let url = DownloadStore.downloadsDirectory().appendingPathComponent("Burp-" + activeHost + "-" + f.string(from: Date()) + ".xml")
                                    try? text.write(to: url, atomically: true, encoding: .utf8)
                                    exportURL = url
                                    showShare = true
                                }
                            }
                            .font(.caption)
                        }
                        Section("Analisis") {
                            Button("Peta tracker pihak ketiga") { showingTrackerMap = true }
                            Button("Profil sidik jari") { showingFingerprint = true }
                            Button("DOM diff (perubahan halaman)") { showingDomDiff = true }
                            Button(scanningSinks ? "Memindai…" : "Pemindai sink (celah keamanan)") {
                                scanningSinks = true
                                session.scanPageSinks { findings in
                                    sinkFindings = findings
                                    scanningSinks = false
                                    showingSinkScan = true
                                }
                            }
                            .disabled(scanningSinks)
                            if let perf = hostEvents.last(where: { $0.kind == .perf }) {
                                Button("Waterfall — waktu muat") { waterfallEvent = perf }
                            }
                            Button("Timeline & Diagnosis DRM") { showingDrmTimeline = true }
                            Button("Cookie pihak ketiga") { showingThirdParty = true }
                            Button("Replay berurutan (dengan jeda)") { showingSeqReplay = true }
                            Button("Statistik rekaman") { showingStats = true }
                            Button("Sesi rekaman (bernama)") { showingSessions = true }
                            Button("Rule rekam-otomatis per host") { showingAutoRecord = true }
                            Button("Bandingkan dua event") { showingCompareEvents = true }
                            Button("Impor HAR") { showingHARImport = true }
                            Button("Ringkasan AI (agregat teredaksi)") { showingAISummary = true }
                            Button("Log chain-of-custody") { showingCustody = true }
                        }
                        Section("Timeline") {
                            ForEach(filtered) { event in
                                DisclosureGroup(isExpanded: Binding(
                                    get: { expanded.contains(event.id) },
                                    set: { isOn in if isOn { expanded.insert(event.id) } else { expanded.remove(event.id) } }
                                )) {
                                    ForensicDetailView(event: event, hostEvents: hostEvents, onReplay: { replayEvent = event }, onAnnotate: { id, flagged, note in
                                        session.annotateForensicEvent(id: id, host: activeHost, flagged: flagged, note: note)
                                    })
                                } label: {
                                    ForensicRowView(event: event)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
                if !hostEvents.isEmpty {
                    VStack(spacing: 8) {
                        HStack {
                            Button("Ekspor JSON") {
                                exportURL = session.exportForensics(host: activeHost)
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
                            Button("Ekspor HTML") {
                                exportURL = session.exportForensicsHTML(host: activeHost)
                                showShare = exportURL != nil
                            }
                            .buttonStyle(.bordered)
                            Button("Ekspor semua request (.sh + .php + .py)") {
                                let reqs = hostEvents.filter { $0.kind == .request }
                                let f = DateFormatter()
                                f.dateFormat = "yyyyMMdd-HHmm"
                                let stamp = activeHost + "-" + f.string(from: Date())
                                let dir = DownloadStore.downloadsDirectory()
                                let sh = dir.appendingPathComponent("semua-request-" + stamp + ".sh")
                                let php = dir.appendingPathComponent("semua-request-" + stamp + ".php")
                                let py = dir.appendingPathComponent("semua-request-" + stamp + ".py")
                                try? RequestScriptBuilder.combinedSh(events: reqs).write(to: sh, atomically: true, encoding: .utf8)
                                try? RequestScriptBuilder.combinedPhp(events: reqs).write(to: php, atomically: true, encoding: .utf8)
                                try? RequestScriptBuilder.combinedPy(events: reqs).write(to: py, atomically: true, encoding: .utf8)
                                allReqScriptURLs = [sh, php, py]
                                showAllReqShare = true
                            }
                            .buttonStyle(.bordered)
                            Spacer()
                        }
                        HStack {
                            Button(session.hasForensicBaseline(host: activeHost) ? "Baseline tersimpan ✓" : "Jadikan baseline") {
                                session.saveForensicBaseline(host: activeHost)
                            }
                            .buttonStyle(.bordered)
                            Button("Bandingkan dengan baseline") {
                                if let base = session.loadForensicBaseline(host: activeHost) {
                                    diff = ForensicDiff.compute(baseline: base, current: hostEvents)
                                    showDiff = true
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(!session.hasForensicBaseline(host: activeHost))
                            Button("Bandingkan dua rekaman") { showingCompare = true }
                                .buttonStyle(.bordered)
                            Spacer()
                            Text("Tersimpan di Downloads (tab Files)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle("Rekam Forensik")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showShare) {
                if let url = exportURL { ShareLink(item: url) { Label("Bagikan laporan forensik", systemImage: "square.and.arrow.up") }.presentationDetents([.medium]) }
            }
            .sheet(isPresented: $showAllReqShare) {
                List(allReqScriptURLs, id: \.self) { u in
                    ShareLink("Bagikan " + u.lastPathComponent, item: u)
                }
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
                .presentationDetents([.medium])
            }
            .sheet(isPresented: $showDiff) {
                if let d = diff { ForensicDiffView(diff: d).mjrSheetGlass().scrollContentBackground(.hidden) }
            }
            .sheet(item: $replayEvent) { event in
                ReplayView(event: event)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingIntercept) {
                InterceptRulesView(session: session)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingCallGraph) {
                CallGraphView(events: hostEvents)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingDrmTimeline) {
                DrmTimelineView(allEvents: session.forensicEvents.values.flatMap { $0 }, activeHost: activeHost)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingThirdParty) {
                ThirdPartyCookiesView(hostEvents: hostEvents, pageHost: activeHost)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingCompare) {
                CompareRecordingsView(allEvents: session.forensicEvents)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingSeqReplay) {
                SequentialReplayView(hostEvents: hostEvents)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingStats) {
                RecordingStatsView(allEvents: session.forensicEvents)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingSessions) {
                ForensicSessionsView(session: session, host: activeHost)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingAutoRecord) {
                AutoRecordRulesView(session: session)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingCustody) {
                CustodyLogView()
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingCompareEvents) {
                CompareEventsView(events: hostEvents, host: activeHost)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingAISummary) {
                ForensicAISummaryView(session: session, host: activeHost, events: hostEvents)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .fileImporter(isPresented: $showingHARImport, allowedContentTypes: [UTType(filenameExtension: "har") ?? .json, .json], allowsMultipleSelection: false) { result in
                if case let .success(urls) = result, let url = urls.first {
                    let name = "Impor " + url.deletingPathExtension().lastPathComponent
                    let read = { (u: URL) -> Data? in try? Data(contentsOf: u) }
                    if url.startAccessingSecurityScopedResource() {
                        defer { url.stopAccessingSecurityScopedResource() }
                        if let data = read(url) { session.importHARSession(data: data, name: name) }
                    } else if let data = read(url) {
                        session.importHARSession(data: data, name: name)
                    }
                }
            }
            .sheet(isPresented: $showingSecrets) {
                SecretScanView(findings: secretFindings)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingTrackerMap) {
                TrackerMapView(hostEvents: hostEvents, pageHost: activeHost)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingFingerprint) {
                FingerprintView(hostEvents: hostEvents, session: session)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingDomDiff) {
                DomDiffView(hostEvents: hostEvents)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingSinkScan) {
                SinkScanView(findings: sinkFindings)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(isPresented: $showingDrmScan) {
                DrmScanView(result: drmScan, eme: emeScan, swEme: swEmeScan)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .sheet(item: $waterfallEvent) { event in
                if let p = event.perf { WaterfallView(snapshot: p).mjrSheetGlass().scrollContentBackground(.hidden) }
            }
            .sheet(item: $session.pendingBreakpoint) { event in
                BreakpointSheet(event: event, session: session)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
            .onAppear { session.loadInterceptRules(); session.loadAutoRecordRules() }
        }
    }
}

struct ForensicRowView: View {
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
        case .dom: return "list.bullet.rectangle"
        case .track: return "eye.slash"
        case .sse: return "antenna.radiowaves.left.and.right"
        case .eval: return "function"
        case .wasm: return "cpu"
        case .intercept: return "arrow.triangle.2.circlepath"
        case .webrtc: return "phone.arrow.up.right"
        case .sw: return "gearshape.2"
        case .idb: return "internaldrive"
        case .perf: return "chart.bar"
        case .drm: return "lock.fill"
        case .permission: return "lock.shield"
        case .console: return "exclamationmark.triangle"
        case .storage: return "externaldrive"
        }
    }

    private var tint: Color {
        switch event.kind {
        case .request: return event.m3u8 != nil ? .purple : .blue
        case .hmac: return .orange
        case .key: return .green
        case .hash: return .gray
        case .ws: return .teal
        case .dom: return .indigo
        case .track: return .red
        case .sse: return .cyan
        case .eval: return .purple
        case .wasm: return .gray
        case .intercept: return .orange
        case .webrtc: return .mint
        case .sw: return .brown
        case .idb: return .pink
        case .perf: return .yellow
        case .drm: return .purple
        case .permission: return .green
        case .console: return .red
        case .storage: return .indigo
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
        case .dom:
            return "DOM · " + String(event.message.split(separator: "\n").first ?? "struktur halaman")
        case .track:
            return "Pelacak: " + event.message
        case .sse:
            return "SSE ← " + (URL(string: event.url)?.host ?? event.url)
        case .eval:
            return "eval: " + String(event.message.prefix(60))
        case .wasm:
            return "WebAssembly: " + String(event.message.prefix(60))
        case .intercept:
            return event.bpId.isEmpty ? "Intercept: " + event.message : "Breakpoint: " + event.message
        case .webrtc:
            return "WebRTC: " + String(event.message.split(separator: "\n").first ?? "peer connection")
        case .sw:
            return "SW/Cache: " + String(event.message.split(separator: "\n").first ?? "service worker")
        case .idb:
            return "IndexedDB: " + String(event.message.split(separator: "\n").first ?? "database")
        case .perf:
            return "Waterfall · " + String(event.perf?.resources.count ?? 0) + " request"
        case .drm:
            return "DRM: " + String(event.message.split(separator: "\n").first ?? "DRM dipakai")
        case .permission:
            return "Izin: " + String(event.message.split(separator: "\n").first ?? "")
        case .console:
            return "Console: " + String(event.message.prefix(90))
        case .storage:
            return "Storage: " + String(event.message.prefix(90))
        }
    }

    private var subtitle: String {
        switch event.kind {
        case .request:
            var bits: [String] = []
            if event.drmLicense { bits.append("Lisensi DRM") }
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
        case .dom:
            let lines = event.message.split(separator: "\n").count
            return lines > 1 ? "\(lines) item (skrip/iframe/perubahan DOM)" : String(event.message.prefix(90))
        case .track:
            return event.stack.isEmpty ? "dipanggil dari halaman" : String(event.stack.split(separator: "\n").first ?? "")
        case .sse:
            return String(event.message.prefix(90))
        case .eval:
            return event.stack.isEmpty ? "kode dijalankan halaman" : String(event.stack.split(separator: "\n").first ?? "")
        case .wasm:
            return event.stack.isEmpty ? "modul dimuat halaman" : String(event.stack.split(separator: "\n").first ?? "")
        case .intercept:
            return (event.method.isEmpty ? "" : event.method + " ") + event.url
        case .webrtc:
            return String(event.message.prefix(90))
        case .sw:
            return String(event.message.prefix(90))
        case .idb:
            return String(event.message.prefix(90))
        case .perf:
            if let p = event.perf { return "navigasi " + String(p.navigation?.dur ?? 0) + " ms · " + String(p.resources.count) + " resource" }
            return String(event.message.prefix(90))
        case .drm:
            return event.keyInfo.isEmpty ? String(event.message.prefix(90)) : event.keyInfo + (event.algo.isEmpty ? "" : " · " + event.algo)
        case .permission, .console, .storage:
            return String(event.message.prefix(90))
        }
    }

    private var timeString: String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: event.time)
    }
}

/// Thumbnail screenshot yang diambil otomatis saat event penting (item 45).
private struct ScreenshotImage: View {
    var name: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .cornerRadius(6)
            } else {
                Text("Screenshot tersimpan: " + name + " (tab Files → Downloads → Forensik-Shots)").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .onAppear {
            let path = DownloadStore.downloadsDirectory().appendingPathComponent("Forensik-Shots").appendingPathComponent(name).path
            image = UIImage(contentsOfFile: path)
        }
    }
}

struct ForensicDetailView: View {
    var event: ForensicEvent
    var hostEvents: [ForensicEvent] = []
    var onReplay: (() -> Void)? = nil
    var onAnnotate: ((UUID, Bool, String) -> Void)? = nil
    @State private var flaggedState = false
    @State private var noteState = ""
    @State private var mediaSaving = false
    @State private var mediaSaved: String?
    @State private var gqlLoading = false
    @State private var gqlTypes: [String]?
    @State private var mapLoading = false
    @State private var drmExportURL: URL?
    @State private var drmScriptURLs: [URL] = []
    @State private var drmBundleURL: URL?
    @State private var playerConfigURLs: [URL] = []
    @State private var licenseComparing = false
    @State private var drmHarURL: URL?
    @State private var decryptingVideo = false
    @State private var decryptedVideoURL: URL?
    @State private var licenseCompareResults: [(name: String, status: Int, bytes: Int, preview: String)] = []
    @State private var reqScriptURLs: [URL] = []
    @State private var mapSources: [String]?
    @State private var apiTesterSent = false
    @State private var drmPdfURL: URL?

    /// Basis URL manifest (skema + host + folder) — segmen stream
    /// berbagi basis ini dengan manifestnya.
    private func compareLicense(license: ForensicEvent, drm: ForensicEvent) async -> [(name: String, status: Int, bytes: Int, preview: String)] {
        guard let url = URL(string: license.url) else { return [] }
        let body: Data? = {
            if !license.reqBody.isEmpty && license.reqBody != "[binary]" { return Data(license.reqBody.utf8) }
            if !drm.hex.isEmpty, let d = Data(hexString: drm.hex) { return d }
            return nil
        }()
        let variants: [(String, [String: String])] = [
            ("Asli (semua header)", license.reqHeaders),
            ("Tanpa Authorization", license.reqHeaders.filter { $0.key.lowercased() != "authorization" }),
            ("Tanpa Cookie", license.reqHeaders.filter { $0.key.lowercased() != "cookie" }),
        ]
        var out: [(name: String, status: Int, bytes: Int, preview: String)] = []
        for (name, headers) in variants {
            var req = URLRequest(url: url)
            req.httpMethod = license.method.isEmpty ? "POST" : license.method
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            req.httpBody = body
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let preview = String(data: data.prefix(120), encoding: .utf8) ?? ""
                out.append((name, status, data.count, preview))
            } catch {
                out.append((name, 0, 0, "gagal: " + error.localizedDescription))
            }
        }
        return out
    }
    private func streamBase(url: String) -> String {
        guard let u = URL(string: url), let host = u.host else { return "" }
        var path = u.path
        if let last = path.lastIndex(of: "/") { path = String(path[..<last]) }
        return (u.scheme ?? "https") + "://" + host + path
    }

    /// Total byte segmen dari header content-length (dipakai section sesi
    /// streaming). Fungsi biasa, bukan ViewBuilder — loop `for` tidak boleh
    /// ada di dalam closure ViewBuilder.
    private func streamByteTotals(for reqs: [ForensicEvent]) -> (bytes: Int, known: Bool) {
        var bytes = 0
        var known = false
        for r in reqs {
            for (k, v) in r.resHeaders where k.lowercased() == "content-length" {
                if let n = Int(v) { bytes += n; known = true }
            }
        }
        return (bytes, known)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            flagSection
            screenshotSection
            stackSection
            tokensSection
            hmacSection
            keySection
            drmSection
            streamingSessionSection
            wsSection
            domSection
            trackSection
            sseSection
            evalSection
            wasmSection
            interceptSection
            webrtcSection
            swSection
            idbSection
            perfSection
            m3u8Section
            requestSection
            graphqlSection
            extraKindSection
            jsonSection
            jwtSection
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var flagSection: some View {
        DetailSection(title: "Tandai & catatan") {
            if event.flagged { Text("Event ini ditandai ⭐").font(.caption).foregroundStyle(.orange) }
            if onAnnotate != nil {
                Toggle("Ditandai", isOn: $flaggedState)
                    .font(.caption)
                    .onChange(of: flaggedState) { _ in onAnnotate?(event.id, flaggedState, noteState) }
                TextField("Catatan untuk event ini…", text: $noteState)
                    .font(.caption)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { onAnnotate?(event.id, flaggedState, noteState) }
                Button("Simpan catatan") { onAnnotate?(event.id, flaggedState, noteState) }
                    .font(.caption)
            }
            if !event.note.isEmpty { Text("Catatan: " + event.note).font(.caption2).foregroundStyle(.secondary) }
        }
        .onAppear { flaggedState = event.flagged; noteState = event.note }
    }

    private var jsonBody: (label: String, value: Any)? {
        for (label, text) in [("Response", event.resBody), ("Request", event.reqBody)] {
            guard text.count < 200_000, !text.isEmpty, let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) else { continue }
            return (label, obj)
        }
        return nil
    }

    @ViewBuilder private var jsonSection: some View {
        if let jb = jsonBody {
            DetailSection(title: "Pohon JSON (" + jb.label + ")") {
                JSONTreeView(value: jb.value, label: "root")
            }
        }
    }

    @ViewBuilder private var jwtSection: some View {
        if let jwt = WebForensics.firstFullJWT(in: event), let payload = WebForensics.decodeJWTPayload(jwt) {
            DetailSection(title: "Payload JWT (lengkap, klaim sensitif disamarkan)") {
                Text(payload).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var graphqlSection: some View {
        if event.isGraphQL {
            DetailSection(title: "GraphQL") {
                Text("Operasi: " + (event.gqlOperation.isEmpty ? "?" : event.gqlOperation)).font(.caption)
                let keys = graphqlVariableKeys(event.reqBody)
                if !keys.isEmpty { Text("Kunci variables (bukan nilainya): " + keys.joined(separator: ", ")).font(.caption2).foregroundStyle(.secondary) }
            }
        }
    }

    private func graphqlVariableKeys(_ body: String) -> [String] {
        guard let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vars = obj["variables"] as? [String: Any] else { return [] }
        return vars.keys.sorted()
    }

    @ViewBuilder private var extraKindSection: some View {
        if event.kind == .permission || event.kind == .console || event.kind == .storage {
            DetailSection(title: event.kind == .permission ? "Izin" : event.kind == .console ? "Error halaman" : "Penyimpanan") {
                if !event.message.isEmpty { Text(event.message).font(.caption).textSelection(.enabled) }
                if !event.stack.isEmpty { Text(event.stack).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled) }
            }
        }
    }

    @ViewBuilder private var screenshotSection: some View {
        if !event.screenshot.isEmpty {
            DetailSection(title: "Screenshot saat event ini") {
                ScreenshotImage(name: event.screenshot)
            }
        }
    }

    @ViewBuilder private var stackSection: some View {
        if !event.stack.isEmpty {
            DetailSection(title: "Siapa yang memanggil") {
                Text(event.stack).font(.caption2).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var tokensSection: some View {
        if !event.tokens.isEmpty {
            DetailSection(title: "Token yang ditemukan") {
                ForEach(event.tokens) { t in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.kind + " · " + t.location + " · " + t.name).font(.caption).bold()
                        Text(t.value).font(.caption2).textSelection(.enabled)
                        if !t.detail.isEmpty { Text(t.detail).font(.caption2).foregroundStyle(.secondary) }
                        TokenRecipeView(token: t, hostEvents: hostEvents)
                    }
                    .padding(.bottom, 4)
                }
            }
        }
    }

    @ViewBuilder private var hmacSection: some View {
        if event.kind == .hmac {
            DetailSection(title: "HMAC — cara dibuat") {
                if !event.keyInfo.isEmpty { Text("Kunci: " + event.keyInfo).font(.caption2) }
                if !event.message.isEmpty { Text("Pesan yang ditandatangani:").font(.caption2).bold(); Text(event.message).font(.caption2).textSelection(.enabled) }
                if !event.hex.isEmpty { Text("Hasil (hex): " + event.hex).font(.caption2).textSelection(.enabled) }
                if !event.b64.isEmpty { Text("Hasil (base64): " + event.b64).font(.caption2).textSelection(.enabled) }
            }
        }
    }

    @ViewBuilder private var keySection: some View {
        if event.kind == .key {
            DetailSection(title: "Kunci — dari mana") {
                Text(event.keyInfo).font(.caption2).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var drmSection: some View {
        if event.kind == .drm {
            DetailSection(title: "DRM — apa yang dipakai halaman ini") {
                if !event.keyInfo.isEmpty { Text("Sistem: " + event.keyInfo).font(.caption2).bold() }
                if !event.algo.isEmpty { Text("Jenis: " + event.algo).font(.caption2) }
                if !event.message.isEmpty { Text(event.message).font(.caption2).textSelection(.enabled) }
                if !event.hex.isEmpty { Text("initData (hex): " + event.hex).font(.caption2).textSelection(.enabled) }
                if !event.drmKids.isEmpty { Text("KID: " + event.drmKids.joined(separator: ", ")).font(.caption2).textSelection(.enabled) }
                Text("Kunci konten tidak bisa dilihat — kunci itu hidup di dalam CDM (modul DRM browser). Yang bisa dicatat: sistem DRM, initData/pssh (berisi KID), URL server lisensi (cari request fetch/XHR setelah event lisensi), dan status kunci.").font(.caption2).foregroundStyle(.secondary)
                if event.drmSystem == "FairPlay" || event.keyInfo.contains("FairPlay") {
                    Text("FairPlay: challenge/initData ini + SPC (body request lisensi di bawah) yang dikirim ke server kunci.").font(.caption2).foregroundStyle(.secondary)
                }
                if !event.frame.isEmpty {
                    Text("Frame (iframe): " + event.frame).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !event.videoState.isEmpty {
                    Text("Video saat event ini: " + event.videoState).font(.caption2).foregroundStyle(.secondary)
                }
                if !event.drmSession.isEmpty {
                    let cycle = hostEvents.filter { $0.kind == .drm && $0.drmSession == event.drmSession }.sorted(by: { $0.time < $1.time })
                    if cycle.count > 1 {
                        Text("Siklus sesi " + event.drmSession + " (" + String(cycle.count) + " event):").font(.caption2).bold()
                        ForEach(cycle) { e in
                            Text(String(e.message.split(separator: "\n").first ?? "")).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                if !event.hex.isEmpty {
                    Button("Simpan challenge/pssh (.json)") {
                        let f = DateFormatter()
                        f.dateFormat = "yyyyMMdd-HHmm"
                        let obj: [String: Any] = ["sistem": event.drmSystem.isEmpty ? event.keyInfo : event.drmSystem, "jenis": event.algo, "kids": event.drmKids, "hex": event.hex, "url": event.url, "waktu": ISO8601DateFormatter().string(from: event.time)]
                        let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
                        let url = DownloadStore.downloadsDirectory().appendingPathComponent("DRM-challenge-" + f.string(from: Date()) + ".json")
                        if let data = data { try? data.write(to: url); drmExportURL = url }
                    }
                    .font(.caption2)
                    if let u = drmExportURL { ShareLink("Bagikan challenge (.json)", item: u).font(.caption2) }
                }
                if event.algo == "license" {
                    if let license = hostEvents.first(where: { $0.kind == .request && $0.drmLicense && $0.time >= event.time && $0.time.timeIntervalSince(event.time) <= 10 }) {
                        Text("Server lisensi: " + license.method + " " + license.url).font(.caption2).foregroundStyle(.secondary)
                        let authHeaders = license.reqHeaders.filter { k, _ in let lk = k.lowercased(); return lk.contains("auth") || lk == "cookie" || lk.hasPrefix("x-api") || lk.contains("token") }
                        if !authHeaders.isEmpty {
                            Text("Header otorisasi yang dipakai ke server lisensi:").font(.caption2).bold()
                            ForEach(authHeaders.sorted(by: { $0.key < $1.key }), id: \.0) { kv in
                                Text(kv.key + ": " + String(kv.value.prefix(60)) + (kv.value.count > 60 ? "…" : "")).font(.caption2).textSelection(.enabled)
                            }
                        } else {
                            Text("Tanpa header otorisasi — server lisensi terbuka, atau otentikasi lewat cookie sesi.").font(.caption2).foregroundStyle(.secondary)
                        }
                        Text("Body replay: " + (license.reqBody.isEmpty || license.reqBody == "[binary]" ? "initData (challenge asli biner tidak terekam — server bisa menolak)" : "body request yang terekam")).font(.caption2).foregroundStyle(.secondary)
                        Button(licenseComparing ? "Membandingkan…" : "Bandingkan lisensi (asli / tanpa auth / tanpa cookie)") {
                            licenseComparing = true
                            Task {
                                let results = await compareLicense(license: license, drm: event)
                                await MainActor.run { licenseCompareResults = results; licenseComparing = false }
                            }
                        }
                        .font(.caption2)
                        .disabled(licenseComparing)
                        ForEach(Array(licenseCompareResults.enumerated()), id: \.offset) { _, r in
                            Text(r.name + ": HTTP \(r.status) · \(r.bytes) byte" + (r.preview.isEmpty ? "" : " — " + r.preview)).font(.caption2).textSelection(.enabled)
                        }
                        Button("Simpan script lisensi (.sh + .php + .py)") {
                            let f = DateFormatter()
                            f.dateFormat = "yyyyMMdd-HHmm"
                            let stamp = f.string(from: Date())
                            let dir = DownloadStore.downloadsDirectory()
                            let sh = dir.appendingPathComponent("drm-license-" + stamp + ".sh")
                            let php = dir.appendingPathComponent("drm-license-" + stamp + ".php")
                            let py = dir.appendingPathComponent("drm-license-" + stamp + ".py")
                            try? DrmScriptBuilder.shScript(license: license, drm: event).write(to: sh, atomically: true, encoding: .utf8)
                            try? DrmScriptBuilder.phpScript(license: license, drm: event).write(to: php, atomically: true, encoding: .utf8)
                            try? DrmScriptBuilder.pythonScript(license: license, drm: event).write(to: py, atomically: true, encoding: .utf8)
                            drmScriptURLs.append(contentsOf: [sh, php, py])
                        }
                        .font(.caption2)
                        ForEach(drmScriptURLs, id: \.self) { u in
                            ShareLink("Bagikan " + u.lastPathComponent, item: u).font(.caption2)
                        }
                    } else {
                        Text("Request server lisensi tidak tertangkap di rekaman ini (mungkin dikirim sebelum rekaman dimulai, atau bukan lewat fetch/XHR).").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if event.algo == "clearkey-key" {
                    let keyHex = WebForensics.hexFromBase64URL(event.hex)
                    let kid = event.drmKids.first ?? ""
                    Text("Dekripsi offline — kunci ini memang dikirim sebagai JSON, jadi bisa dipakai di luar CDM:").font(.caption2).bold()
                    if !keyHex.isEmpty {
                        Text("ffmpeg -decryption_key " + keyHex + " -i input.mp4 -c copy output.mp4").font(.caption2).textSelection(.enabled)
                        Button("Salin perintah ffmpeg") { UIPasteboard.general.string = "ffmpeg -decryption_key " + keyHex + " -i input.mp4 -c copy output.mp4" }
                            .font(.caption2)
                        if !kid.isEmpty {
                            Text("shaka-packager --enable_raw_key_decryption --keys label=" + kid + ":key=" + keyHex + " in=input.mp4,stream=video,output=output.mp4").font(.caption2).textSelection(.enabled)
                        }
                        Button(decryptingVideo ? "Mengunduh + mendekripsi…" : "Unduh + dekripsi video ini") {
                            decryptingVideo = true
                            Task {
                                let keyData = Data(hexString: keyHex)
                                let manifest = hostEvents.first(where: { $0.kind == .request && $0.m3u8 != nil })
                                var result: URL?
                                if let keyData = keyData, let m = manifest, let url = URL(string: m.url) {
                                    result = try? await MediaEngine.saveHLS(playlistURL: url, headers: m.reqHeaders, decryptKey: keyData)
                                }
                                await MainActor.run {
                                    decryptedVideoURL = result
                                    decryptingVideo = false
                                }
                            }
                        }
                        .font(.caption2)
                        .disabled(decryptingVideo)
                        if let u = decryptedVideoURL { ShareLink("Bagikan video terdekripsi", item: u).font(.caption2) }
                        Button("Simpan key file ClearKey (.json)") {
                            let f = DateFormatter()
                            f.dateFormat = "yyyyMMdd-HHmm"
                            let obj: [String: Any] = ["keys": [["kty": "oct", "k": event.hex, "kid": kid]]]
                            if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
                                let url = DownloadStore.downloadsDirectory().appendingPathComponent("clearkey-" + f.string(from: Date()) + ".json")
                                try? data.write(to: url)
                                drmExportURL = url
                            }
                        }
                        .font(.caption2)
                    }
                    Text("Ganti input.mp4 dengan file video terenkripsinya (unduh dulu dari tab Media).").font(.caption2).foregroundStyle(.secondary)
                }
                if event.algo == "aes128-key" {
                    let rawIV = hostEvents.first { $0.m3u8?.drmKeyURI == event.url }?.m3u8?.drmKeyIV ?? ""
                    let ivHex = rawIV.hasPrefix("0x") ? String(rawIV.dropFirst(2)) : rawIV
                    let iv = ivHex.isEmpty ? "00000000000000000000000000000000" : ivHex
                    Text("Dekripsi segmen dengan openssl:").font(.caption2).bold()
                    Text("openssl enc -d -aes-128-cbc -K " + event.hex + " -iv " + iv + " -in segmen.ts -out segmen-plain.ts").font(.caption2).textSelection(.enabled)
                    if rawIV.isEmpty { Text("IV tidak tertulis di playlist — IV default = nomor urut segmen (0 untuk segmen pertama, sebagai hex 16 byte).").font(.caption2).foregroundStyle(.secondary) }
                    Button("Salin perintah openssl") { UIPasteboard.general.string = "openssl enc -d -aes-128-cbc -K " + event.hex + " -iv " + iv + " -in segmen.ts -out segmen-plain.ts" }
                        .font(.caption2)
                }
            }
        }
    }

    @ViewBuilder private var streamingSessionSection: some View {
        // Sesi streaming DRM: semua request yang jadi satu aliran
        // dengan stream terproteksi ini — manifest, API pemutar yang
        // mengeluarkannya, request lisensi, dan segmen-segmennya.
        if event.algo == "m3u8" || event.algo == "mpd" || event.algo == "api" {
            DetailSection(title: "Sesi streaming DRM — semua request") {
                let base = streamBase(url: event.url)
                let streamReqs = hostEvents.filter { $0.kind == .request && (base.isEmpty ? false : $0.url.hasPrefix(base)) }
                let apiReqs = hostEvents.filter { $0.kind == .request && !$0.resBody.isEmpty && $0.resBody.contains(event.url) }
                let licReqs = hostEvents.filter { $0.kind == .request && $0.drmLicense && $0.time >= event.time }
                let segs = streamReqs.filter { $0.url != event.url }
                let (bytes, bytesKnown) = streamByteTotals(for: streamReqs)
                Text("Manifest: " + event.url).font(.caption2).textSelection(.enabled)
                if !apiReqs.isEmpty {
                    Text("API pemutar yang mengeluarkan manifest ini:").font(.caption2).bold()
                    ForEach(apiReqs) { a in
                        Text(a.method + " " + a.url).font(.caption2).textSelection(.enabled)
                    }
                }
                Text("Request lisensi: \(licReqs.count)" + (licReqs.first.map { " — " + $0.method + " " + $0.url } ?? "")).font(.caption2).textSelection(.enabled)
                Text("Segmen/media dari manifest ini: \(segs.count) request" + (bytesKnown ? " · ~\(bytes) byte (dari header content-length)" : "")).font(.caption2)
                ForEach(Array(segs.prefix(8))) { s in
                    Text(s.method + " " + (URL(string: s.url)?.lastPathComponent ?? s.url) + (s.status > 0 ? " · HTTP \(s.status)" : "")).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                if segs.count > 8 { Text("…dan \(segs.count - 8) segmen lagi (lihat Timeline, filter Request).").font(.caption2).foregroundStyle(.secondary) }
                Button("Ekspor sesi streaming ini (.json)") {
                    let f = DateFormatter()
                    f.dateFormat = "yyyyMMdd-HHmm"
                    let obj: [String: Any] = [
                        "manifest": event.url,
                        "api": apiReqs.map { $0.method + " " + $0.url },
                        "licenseRequests": licReqs.map { $0.method + " " + $0.url },
                        "segments": segs.map { $0.method + " " + $0.url + " HTTP \($0.status)" },
                        "exportedAt": ISO8601DateFormatter().string(from: Date())
                    ]
                    if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
                        let url = DownloadStore.downloadsDirectory().appendingPathComponent("DRM-sesi-" + f.string(from: Date()) + ".json")
                        try? data.write(to: url)
                        drmExportURL = url
                    }
                }
                .font(.caption2)
                if let u = drmExportURL { ShareLink("Bagikan sesi (.json)", item: u).font(.caption2) }
                Button("Ekspor bundle sesi DRM (.zip)") {
                    let f = DateFormatter()
                    f.dateFormat = "yyyyMMdd-HHmm"
                    let stamp = f.string(from: Date())
                    var files: [(name: String, data: Data)] = []
                    if let m = hostEvents.first(where: { $0.kind == .request && $0.m3u8 != nil && !$0.resBody.isEmpty }) {
                        files.append(("manifest.m3u8", Data(m.resBody.utf8)))
                    } else if let m = hostEvents.first(where: { $0.kind == .request && $0.url.lowercased().hasSuffix(".mpd") && !$0.resBody.isEmpty }) {
                        files.append(("manifest.mpd", Data(m.resBody.utf8)))
                    }
                    if let ch = hostEvents.first(where: { $0.kind == .drm && !$0.hex.isEmpty && $0.algo != "aes128-key" }), let d = Data(hexString: ch.hex) {
                        files.append(("challenge.bin", d))
                    }
                    if let license = hostEvents.first(where: { $0.kind == .request && $0.drmLicense }) {
                        files.append(("license-request.txt", Data((license.method + " " + license.url + "\n" + license.reqBody).utf8)))
                        if !license.resBody.isEmpty { files.append(("license-response.txt", Data(license.resBody.utf8))) }
                        files.append(("license-script.sh", Data(DrmScriptBuilder.shScript(license: license, drm: event).utf8)))
                        files.append(("license-script.php", Data(DrmScriptBuilder.phpScript(license: license, drm: event).utf8)))
                        files.append(("license-script.py", Data(DrmScriptBuilder.pythonScript(license: license, drm: event).utf8)))
                    }
                    let obj: [String: Any] = ["manifest": event.url, "kids": event.drmKids, "system": event.drmSystem, "exportedAt": ISO8601DateFormatter().string(from: Date())]
                    if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
                        files.append(("sesi.json", data))
                    }
                    let zip = ZipBuilder.zip(files: files)
                    let url = DownloadStore.downloadsDirectory().appendingPathComponent("DRM-bundle-" + stamp + ".zip")
                    try? zip.write(to: url)
                    drmBundleURL = url
                }
                .font(.caption2)
                if let u = drmBundleURL { ShareLink("Bagikan bundle (.zip)", item: u).font(.caption2) }
                Button("Ekspor config player (Shaka + dash.js)") {
                    let f = DateFormatter()
                    f.dateFormat = "yyyyMMdd-HHmm"
                    let stamp = f.string(from: Date())
                    let dir = DownloadStore.downloadsDirectory()
                    let json = dir.appendingPathComponent("player-config-" + stamp + ".json")
                    let js = dir.appendingPathComponent("player-config-" + stamp + ".js")
                    try? PlayerConfigBuilder.shakaConfig(hostEvents: hostEvents).write(to: json, atomically: true, encoding: .utf8)
                    try? PlayerConfigBuilder.dashjsConfig(hostEvents: hostEvents).write(to: js, atomically: true, encoding: .utf8)
                    playerConfigURLs = [json, js]
                }
                .font(.caption2)
                ForEach(playerConfigURLs, id: \.self) { u in
                    ShareLink("Bagikan " + u.lastPathComponent, item: u).font(.caption2)
                }
                Button("Ekspor HAR khusus DRM (.har)") {
                    drmHarURL = HARBuilder.exportDrm(events: hostEvents, host: URL(string: event.url)?.host ?? "web")
                }
                .font(.caption2)
                if let u = drmHarURL { ShareLink("Bagikan HAR DRM (.har)", item: u).font(.caption2) }
                Button("Ekspor laporan DRM (.pdf)") {
                    let f = DateFormatter()
                    f.dateFormat = "yyyyMMdd-HHmm"
                    let host = URL(string: event.url)?.host ?? "web"
                    let url = DownloadStore.downloadsDirectory().appendingPathComponent("DRM-laporan-" + host + "-" + f.string(from: Date()) + ".pdf")
                    let data = DrmReportBuilder.pdf(hostEvents: hostEvents, host: host)
                    try? data.write(to: url)
                    drmPdfURL = url
                }
                .font(.caption2)
                if let u = drmPdfURL { ShareLink("Bagikan laporan DRM (.pdf)", item: u).font(.caption2) }
            }
        }
    }

    @ViewBuilder private var wsSection: some View {
        if event.kind == .ws {
            DetailSection(title: "Pesan WebSocket (\(event.direction == "out" ? "dikirim" : "diterima"))") {
                Text(event.url).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                if !event.message.isEmpty { Text(event.message).font(.caption2).textSelection(.enabled) }
                Button("Salin pesan") { UIPasteboard.general.string = event.message }
            }
        }
    }

    @ViewBuilder private var domSection: some View {
        if event.kind == .dom {
            DetailSection(title: "Struktur halaman") {
                Text(event.message).font(.caption2).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var trackSection: some View {
        if event.kind == .track {
            DetailSection(title: "API pelacakan") {
                Text(event.message).font(.caption2).textSelection(.enabled)
                Text("Halaman ini memanggil API yang biasa dipakai untuk fingerprinting. Lihat \"Siapa yang memanggil\" di atas untuk skrip pemanggilnya.").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var sseSection: some View {
        if event.kind == .sse {
            DetailSection(title: "Pesan Server-Sent Event (diterima)") {
                Text(event.url).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                if !event.message.isEmpty { Text(event.message).font(.caption2).textSelection(.enabled) }
                Button("Salin pesan") { UIPasteboard.general.string = event.message }
            }
        }
    }

    @ViewBuilder private var evalSection: some View {
        if event.kind == .eval {
            DetailSection(title: "Kode yang dieksekusi (eval)") {
                Text(event.message).font(.caption2).textSelection(.enabled)
                Text("eval() / new Function() / setTimeout(string) menjalankan kode sebagai string — tempat umum kode disembunyikan. Lihat \"Siapa yang memanggil\" di atas untuk skrip pemanggilnya.").font(.caption2).foregroundStyle(.secondary)
                if !event.message.isEmpty { DecodeSection(text: event.message) }
            }
        }
    }

    @ViewBuilder private var wasmSection: some View {
        if event.kind == .wasm {
            DetailSection(title: "WebAssembly") {
                Text(event.message).font(.caption2).textSelection(.enabled)
                Text("Halaman ini memuat/mengompilasi modul WebAssembly. Kunci atau logika yang dikompilasi ke WASM tidak bisa dibaca dari sini — yang tercatat hanya kapan dan oleh siapa modul itu dimuat, plus daftar ekspor/impornya bila tertangkap.").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var interceptSection: some View {
        if event.kind == .intercept {
            DetailSection(title: "Intercept / Breakpoint") {
                Text(event.message).font(.caption2).textSelection(.enabled)
                Text(event.method + " " + event.url).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                if !event.bpId.isEmpty { Text("Request ini sempat ditahan breakpoint — dilepas atau dibatalkan dari sheet breakpoint.").font(.caption2).foregroundStyle(.secondary) }
            }
        }
    }

    @ViewBuilder private var webrtcSection: some View {
        if event.kind == .webrtc {
            DetailSection(title: "WebRTC") {
                Text(event.message).font(.caption2).textSelection(.enabled)
                Text("Koneksi realtime halaman ini — ICE candidate, SDP, dan data channel yang lewat.").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var swSection: some View {
        if event.kind == .sw {
            DetailSection(title: "Service Worker / Cache") {
                Text(event.message).font(.caption2).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var idbSection: some View {
        if event.kind == .idb {
            DetailSection(title: "IndexedDB") {
                Text(event.message).font(.caption2).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var perfSection: some View {
        if let p = event.perf {
            DetailSection(title: "Waterfall — waktu muat") {
                if let nav = p.navigation {
                    Text("Navigasi: total \(nav.dur) ms · DOMContentLoaded \(nav.dcl) ms · load \(nav.load) ms · transfer \(nav.tx) B").font(.caption2)
                }
                Text("\(p.resources.count) resource tercatat").font(.caption2).foregroundStyle(.secondary)
                ForEach(p.resources.sorted(by: { $0.dur > $1.dur }).prefix(10), id: \.name) { r in
                    Text("\(r.dur) ms · \(r.type) · \(r.name)").font(.caption2).textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder private var m3u8Section: some View {
        if let m = event.m3u8 {
            DetailSection(title: "Playlist m3u8") {
                Text(m.isMaster ? "Master playlist · \(m.variants) varian kualitas" : "Media playlist · \(m.segments) segmen").font(.caption2)
                ForEach(m.tokenParams, id: \.self) { p in Text("token di URL: " + p).font(.caption2).textSelection(.enabled) }
            }
        }
    }

    @ViewBuilder private var requestSection: some View {
        if event.kind == .request {
            if event.redirected && !event.finalURL.isEmpty && event.finalURL != event.url {
                DetailSection(title: "Rantai redirect") {
                    Text(event.url).font(.caption2).textSelection(.enabled)
                    Text("↓ dialihkan ke").font(.caption2).foregroundStyle(.secondary)
                    Text(event.finalURL).font(.caption2).textSelection(.enabled)
                }
            }
            if event.isGraphQL {
                DetailSection(title: "GraphQL") {
                    if !event.gqlOperation.isEmpty { Text("Operasi: " + event.gqlOperation).font(.caption2) }
                    if !event.reqBody.isEmpty { Text(String(event.reqBody.prefix(1000))).font(.caption2).textSelection(.enabled) }
                    Button(gqlLoading ? "Mengirim…" : "Introspeksi skema") {
                        gqlLoading = true
                        Task {
                            guard let url = URL(string: event.url) else { gqlLoading = false; return }
                            var req = URLRequest(url: url)
                            req.httpMethod = "POST"
                            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                            for (k, v) in event.reqHeaders { req.setValue(v, forHTTPHeaderField: k) }
                            req.httpBody = Data("{\"query\":\"{ __schema { types { name kind } } }\"}".utf8)
                            do {
                                let (data, _) = try await URLSession.shared.data(for: req)
                                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                                let types = ((json?["data"] as? [String: Any])?["__schema"] as? [String: Any])?["types"] as? [[String: Any]] ?? []
                                let names = types.compactMap { $0["name"] as? String }.filter { !$0.hasPrefix("__") }
                                await MainActor.run { gqlTypes = names; gqlLoading = false }
                            } catch {
                                await MainActor.run { gqlTypes = []; gqlLoading = false }
                            }
                        }
                    }
                    .disabled(gqlLoading)
                    if let types = gqlTypes {
                        Text(types.isEmpty ? "Skema kosong / introspeksi ditolak server." : types.joined(separator: ", ")).font(.caption2).textSelection(.enabled)
                    }
                }
            }
            if event.isMedia {
                DetailSection(title: "Media") {
                    Text("File media: " + event.url).font(.caption2).textSelection(.enabled)
                    if !event.mimeType.isEmpty { Text("Tipe: " + event.mimeType).font(.caption2) }
                    Button(mediaSaving ? "Mengunduh…" : "Simpan media") {
                        mediaSaving = true
                        Task {
                            guard let url = URL(string: event.url) else { mediaSaving = false; return }
                            do {
                                let saved: URL
                                if event.url.lowercased().contains(".m3u8") {
                                    saved = try await MediaEngine.saveHLS(playlistURL: url, headers: event.reqHeaders)
                                } else {
                                    saved = try await MediaEngine.saveDirect(url: url, headers: event.reqHeaders)
                                }
                                await MainActor.run { mediaSaved = "Tersimpan: " + saved.lastPathComponent + " (tab Files → Downloads)"; mediaSaving = false }
                            } catch {
                                await MainActor.run { mediaSaved = "Gagal: " + error.localizedDescription; mediaSaving = false }
                            }
                        }
                    }
                    .disabled(mediaSaving)
                    if let s = mediaSaved { Text(s).font(.caption2).foregroundStyle(s.hasPrefix("Gagal") ? .red : .green) }
                    HStack(spacing: 12) {
                        Button("Salin script unduh (.sh)") { UIPasteboard.general.string = DownloadScriptBuilder.scripts(for: event.url, headers: event.reqHeaders).sh }
                        Button("Salin script unduh (.php)") { UIPasteboard.general.string = DownloadScriptBuilder.scripts(for: event.url, headers: event.reqHeaders).php }
                    }
                    .font(.caption2)
                }
            }
            if event.url.lowercased().hasSuffix(".js") {
                DetailSection(title: "Source map") {
                    Button(mapLoading ? "Mengambil…" : "Cek source map") {
                        mapLoading = true
                        Task {
                            guard let url = URL(string: event.url + ".map") else { mapLoading = false; return }
                            var req = URLRequest(url: url)
                            for (k, v) in event.reqHeaders { req.setValue(v, forHTTPHeaderField: k) }
                            do {
                                let (data, _) = try await URLSession.shared.data(for: req)
                                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                                let sources = json?["sources"] as? [String] ?? []
                                await MainActor.run { mapSources = sources; mapLoading = false }
                            } catch {
                                await MainActor.run { mapSources = []; mapLoading = false }
                            }
                        }
                    }
                    .disabled(mapLoading)
                    if let sources = mapSources {
                        if sources.isEmpty {
                            Text("Tidak ada source map untuk file ini.").font(.caption2).foregroundStyle(.secondary)
                        } else {
                            Text(String(sources.count) + " sumber:").font(.caption2)
                            ForEach(sources.prefix(30), id: \.self) { s in Text(s).font(.caption2).textSelection(.enabled) }
                        }
                    }
                }
            }
            if !event.reqHeaders.isEmpty {
                DetailSection(title: "Request header") {
                    ForEach(event.reqHeaders.sorted(by: { $0.key < $1.key }), id: \.key) { k, v in
                        Text(k + ": " + v).font(.caption2).textSelection(.enabled)
                    }
                }
            }
            let setCookies = event.resHeaders.filter { $0.key.lowercased() == "set-cookie" }.map { $0.value }
            let sentCookie = event.reqHeaders.first { $0.key.lowercased() == "cookie" }?.value ?? ""
            if !setCookies.isEmpty || !sentCookie.isEmpty {
                DetailSection(title: "Jalur cookie") {
                    ForEach(setCookies, id: \.self) { c in
                        Text("Diberi halaman: " + c).font(.caption2).textSelection(.enabled)
                    }
                    if !sentCookie.isEmpty {
                        Text("Dikirim ke server: " + sentCookie).font(.caption2).textSelection(.enabled)
                    }
                }
            }
            Button("Replay request ini") { onReplay?() }
                .buttonStyle(.bordered)
            Button(apiTesterSent ? "Terkirim ke API Tester ✓" : "Kirim ke API Tester") {
                _ = EndpointExtractor.sendRequestToApiTester(event)
                apiTesterSent = true
            }
            .buttonStyle(.bordered)
            .disabled(apiTesterSent)
            Button("Salin sebagai cURL") { UIPasteboard.general.string = CurlBuilder.command(for: event) }
            if !event.reqBody.isEmpty {
            if !event.challengeProto.isEmpty {
                DetailSection(title: "Challenge (protobuf)") {
                    Text(event.challengeProto).font(.caption2).textSelection(.enabled)
                    Text("Struktur protobuf dari body request (field: tipe = nilai). Field 2 biasanya berisi LicenseRequest; field 4 (kalau ada) adalah request ID Widevine.").font(.caption2).foregroundStyle(.secondary)
                }
            }
                DetailSection(title: "Request body") { Text(event.reqBody).font(.caption2).textSelection(.enabled) }
                DecodeSection(text: event.reqBody)
            }
            if event.status > 0 {
                DetailSection(title: "Response (\(event.status), \(event.durationMs) ms)") {
                    if !event.resBody.isEmpty { Text(String(event.resBody.prefix(2000))).font(.caption2).textSelection(.enabled) }
                }
                if !event.resBody.isEmpty { DecodeSection(text: event.resBody) }
                let sec = SecurityHeaders.analyze(event.resHeaders)
                DetailSection(title: "Header keamanan (skor \(sec.score)/\(sec.max))") {
                    ForEach(sec.checks, id: \.name) { c in
                        VStack(alignment: .leading, spacing: 1) {
                            Text((c.present ? "Ada " : "Tidak ada ") + c.name + (c.present ? " (+\(c.points))" : "")).font(.caption2).bold().foregroundStyle(c.present ? .green : .orange)
                            Text(c.note).font(.caption2).foregroundStyle(.secondary)
                            if !c.value.isEmpty { Text(String(c.value.prefix(120))).font(.caption2).textSelection(.enabled) }
                        }
                        .padding(.bottom, 2)
                    }
                    Text("Skor dihitung dari header respons request ini saja — header halaman utama bisa berbeda dari header resource lain.").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Button("Simpan script request ini (.sh + .php + .py)") {
                let f = DateFormatter()
                f.dateFormat = "yyyyMMdd-HHmm"
                let stamp = f.string(from: Date())
                let dir = DownloadStore.downloadsDirectory()
                let sh = dir.appendingPathComponent("req-" + stamp + ".sh")
                let php = dir.appendingPathComponent("req-" + stamp + ".php")
                let py = dir.appendingPathComponent("req-" + stamp + ".py")
                try? CurlBuilder.command(for: event).write(to: sh, atomically: true, encoding: .utf8)
                try? PHPScriptBuilder.script(for: event).write(to: php, atomically: true, encoding: .utf8)
                try? RequestScriptBuilder.pythonScript(for: event).write(to: py, atomically: true, encoding: .utf8)
                reqScriptURLs = [sh, php, py]
            }
            .font(.caption2)
            ForEach(reqScriptURLs, id: \.self) { u in
                ShareLink("Bagikan " + u.lastPathComponent, item: u).font(.caption2)
            }
            Text(event.url).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

}

/// "Cara token dibuat": the step-by-step recipe, viewable in the app,
/// copyable, exportable as .md — plus, for server-issued tokens, the
/// curl/PHP scripts that fetch a fresh token (v1.0.99).
private struct TokenRecipeView: View {
    var token: TokenFinding
    var hostEvents: [ForensicEvent]
    @State private var showRecipe = false
    @State private var exportURL: URL?
    @State private var scriptURLs: [URL] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(showRecipe ? "Sembunyikan cara dibuat" : "Lihat cara token dibuat") { showRecipe.toggle() }
                .font(.caption2)
            if showRecipe {
                let recipe = WebForensics.buildRecipe(token: token, hostEvents: hostEvents)
                ForEach(Array(recipe.steps.enumerated()), id: \.offset) { i, s in
                    Text("\(i + 1). " + s).font(.caption2).textSelection(.enabled)
                }
                HStack(spacing: 12) {
                    Button("Salin resep") { UIPasteboard.general.string = recipe.markdown }
                    Button("Ekspor resep (.md)") {
                        let f = DateFormatter()
                        f.dateFormat = "yyyyMMdd-HHmm"
                        let safe = token.name.replacingOccurrences(of: "/", with: "-")
                        let url = DownloadStore.downloadsDirectory().appendingPathComponent("Resep-Token-" + safe + "-" + f.string(from: Date()) + ".md")
                        try? recipe.markdown.write(to: url, atomically: true, encoding: .utf8)
                        exportURL = url
                    }
                }
                .font(.caption2)
                if let u = exportURL { ShareLink("Bagikan resep (.md)", item: u).font(.caption2) }
                if recipe.canRegenerate && !recipe.messageTemplate.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Script generate token (HMAC " + recipe.algo + ") — jalankan di luar app, token baru tiap jalan.").font(.caption2).foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Button("Simpan script PHP") {
                                let f = DateFormatter()
                                f.dateFormat = "yyyyMMdd-HHmm"
                                let safe = token.name.replacingOccurrences(of: "/", with: "-")
                                let url = DownloadStore.downloadsDirectory().appendingPathComponent("token-hmac-" + safe + "-" + f.string(from: Date()) + ".php")
                                try? TokenScriptBuilder.phpHMAC(key: recipe.key, algo: recipe.algo, template: recipe.messageTemplate, tokenName: token.name).write(to: url, atomically: true, encoding: .utf8)
                                scriptURLs.append(url)
                            }
                            Button("Simpan script Python") {
                                let f = DateFormatter()
                                f.dateFormat = "yyyyMMdd-HHmm"
                                let safe = token.name.replacingOccurrences(of: "/", with: "-")
                                let url = DownloadStore.downloadsDirectory().appendingPathComponent("token-hmac-" + safe + "-" + f.string(from: Date()) + ".py")
                                try? TokenScriptBuilder.pythonHMAC(key: recipe.key, algo: recipe.algo, template: recipe.messageTemplate, tokenName: token.name).write(to: url, atomically: true, encoding: .utf8)
                                scriptURLs.append(url)
                            }
                        }
                        .font(.caption2)
                    }
                }
                if token.kind == "JWT" && recipe.canRegenerate {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Script generate JWT (" + recipe.algo + ") — payload contoh iat sekarang + exp 1 jam, sesuaikan isinya.").font(.caption2).foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Button("Simpan script PHP") {
                                let f = DateFormatter()
                                f.dateFormat = "yyyyMMdd-HHmm"
                                let safe = token.name.replacingOccurrences(of: "/", with: "-")
                                let url = DownloadStore.downloadsDirectory().appendingPathComponent("token-jwt-" + safe + "-" + f.string(from: Date()) + ".php")
                                try? TokenScriptBuilder.phpJWT(key: recipe.key, alg: recipe.algo, tokenName: token.name).write(to: url, atomically: true, encoding: .utf8)
                                scriptURLs.append(url)
                            }
                            Button("Simpan script Python") {
                                let f = DateFormatter()
                                f.dateFormat = "yyyyMMdd-HHmm"
                                let safe = token.name.replacingOccurrences(of: "/", with: "-")
                                let url = DownloadStore.downloadsDirectory().appendingPathComponent("token-jwt-" + safe + "-" + f.string(from: Date()) + ".py")
                                try? TokenScriptBuilder.pythonJWT(key: recipe.key, alg: recipe.algo, tokenName: token.name).write(to: url, atomically: true, encoding: .utf8)
                                scriptURLs.append(url)
                            }
                        }
                        .font(.caption2)
                    }
                }
                ForEach(scriptURLs, id: \.self) { u in
                    ShareLink("Bagikan " + u.lastPathComponent, item: u).font(.caption2)
                }
                if token.kind != "HMAC" {
                    if let issuing = WebForensics.issuingRequest(for: token, hostEvents: hostEvents) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Token ini diterbitkan server oleh: " + issuing.method + " " + issuing.url).font(.caption2).foregroundStyle(.secondary)
                            HStack(spacing: 12) {
                                Button("Salin cURL token") { UIPasteboard.general.string = CurlBuilder.command(for: issuing) }
                                Button("Simpan script (.sh + .php + .py)") {
                                    let f = DateFormatter()
                                    f.dateFormat = "yyyyMMdd-HHmm"
                                    let stamp = f.string(from: Date())
                                    let dir = DownloadStore.downloadsDirectory()
                                    let sh = dir.appendingPathComponent("token-" + stamp + ".sh")
                                    let php = dir.appendingPathComponent("token-" + stamp + ".php")
                                    let py = dir.appendingPathComponent("token-" + stamp + ".py")
                                    try? ("#!/bin/sh\n" + CurlBuilder.command(for: issuing) + "\n").write(to: sh, atomically: true, encoding: .utf8)
                                    try? TokenScriptBuilder.phpReplay(event: issuing, tokenName: token.name).write(to: php, atomically: true, encoding: .utf8)
                                    try? TokenScriptBuilder.pythonReplay(event: issuing, tokenName: token.name).write(to: py, atomically: true, encoding: .utf8)
                                    scriptURLs.append(contentsOf: [sh, php, py])
                                }
                            }
                            .font(.caption2)
                        }
                    } else {
                        Text("Request penerbit token tidak ditemukan di rekaman ini — rekam ulang sambil login untuk menangkapnya.").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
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

/// One-tap auto-decode: JWT / base64 / hex / URL-encoded values inside a
/// body or token, shown with a copy button.
private struct DecodeSection: View {
    var text: String
    @State private var decoded: [AutoDecode]? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let decoded = decoded {
                if decoded.isEmpty {
                    Text("Tidak ada nilai yang bisa di-decode (base64/hex/JWT/URL-encoded) di teks ini.").font(.caption2).foregroundStyle(.secondary)
                } else {
                    ForEach(decoded) { d in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.label).font(.caption2).bold()
                            Text(d.value).font(.caption2).textSelection(.enabled)
                            Button("Salin hasil decode") { UIPasteboard.general.string = d.value }
                                .font(.caption2)
                        }
                        .padding(.bottom, 2)
                    }
                }
            } else {
                Button("Decode otomatis (base64/hex/JWT/URL)") {
                    decoded = AutoDecoder.decodings(for: text)
                }
                .font(.caption)
            }
        }
    }
}

// MARK: - v1.0.97: Replay + Diff views

/// Re-sends a recorded request, with the original method/URL/headers/body
/// prefilled and editable. The response is shown right in the sheet.
private struct ReplayView: View {
    var event: ForensicEvent
    @Environment(\.dismiss) private var dismiss
    @State private var method: String
    @State private var url: String
    @State private var headersText: String
    @State private var bodyText: String
    @State private var response = ""
    @State private var sending = false
    @State private var authOverride = ""
    @State private var stripAuth = false
    @State private var delaySeconds = 0

    init(event: ForensicEvent) {
        self.event = event
        _method = State(initialValue: event.method.isEmpty ? "GET" : event.method)
        _url = State(initialValue: event.url)
        _headersText = State(initialValue: event.reqHeaders.sorted(by: { $0.key < $1.key }).map { $0.key + ": " + $0.value }.joined(separator: "\n"))
        _bodyText = State(initialValue: event.reqBody)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Request (bisa diedit)") {
                    TextField("Method", text: $method).autocapitalization(.none).autocorrectionDisabled()
                    TextField("URL", text: $url).autocapitalization(.none).autocorrectionDisabled()
                    Text("Header (satu per baris, format Kunci: Nilai)").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $headersText).font(.system(.caption, design: .monospaced)).frame(minHeight: 90)
                    Text("Body").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $bodyText).font(.system(.caption, design: .monospaced)).frame(minHeight: 90)
                }
                Section("Auth (opsional)") {
                    TextField("Authorization baru (kosong = pakai header di atas)", text: $authOverride).autocapitalization(.none).autocorrectionDisabled()
                    Toggle("Kirim TANPA auth (hapus Authorization + Cookie)", isOn: $stripAuth)
                }
                Section("Jeda sebelum kirim (throttle)") {
                    Picker("Jeda", selection: $delaySeconds) {
                        Text("Tanpa jeda").tag(0)
                        Text("1 detik").tag(1)
                        Text("2 detik").tag(2)
                        Text("5 detik").tag(5)
                        Text("10 detik").tag(10)
                    }
                    Text("Request dikirim setelah jeda — berguna untuk meniru trafik manusia atau menghindari rate limit server.").font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Button(sending ? "Mengirim…" : "Kirim") { send() }
                        .disabled(sending || url.isEmpty)
                }
                if !response.isEmpty {
                    Section("Response") {
                        Text(response).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Replay request")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }

    private func send() {
        guard let requestURL = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            response = "URL tidak valid."
            return
        }
        var request = URLRequest(url: requestURL)
        request.httpMethod = method.uppercased()
        for line in headersText.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            request.setValue(String(parts[1]).trimmingCharacters(in: .whitespaces), forHTTPHeaderField: String(parts[0]).trimmingCharacters(in: .whitespaces))
        }
        if stripAuth {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
            request.setValue(nil, forHTTPHeaderField: "Cookie")
        } else if !authOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            request.setValue(authOverride.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "Authorization")
        }
        if !bodyText.isEmpty { request.httpBody = Data(bodyText.utf8) }
        sending = true
        response = ""
        let started = Date()
        Task {
            if delaySeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
            }
            do {
                let (data, resp) = try await URLSession.shared.data(for: request)
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let text = String(data: data, encoding: .utf8) ?? "[bukan teks, \(data.count) byte]"
                await MainActor.run {
                    response = "HTTP \(status) · \(ms) ms · \(data.count) byte" + (delaySeconds > 0 ? " · jeda \(delaySeconds) dtk" : "") + "\n\n" + String(text.prefix(4000))
                    sending = false
                }
            } catch {
                await MainActor.run {
                    response = "Gagal: " + error.localizedDescription
                    sending = false
                }
            }
        }
    }
}

/// Shows what changed between a saved baseline recording and the current
/// one: new/removed endpoints, new tokens, new cookies, new HMACs.
struct ForensicDiffView: View {
    var diff: ForensicDiff
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if diff.isEmpty {
                    Text("Tidak ada perbedaan dengan baseline — endpoint, header, body, token, cookie, dan HMAC yang sama.")
                        .foregroundStyle(.secondary)
                }
                if !diff.endpointsAdded.isEmpty {
                    Section("Endpoint baru (\(diff.endpointsAdded.count))") {
                        ForEach(diff.endpointsAdded, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }
                }
                if !diff.endpointsRemoved.isEmpty {
                    Section("Endpoint hilang (\(diff.endpointsRemoved.count))") {
                        ForEach(diff.endpointsRemoved, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }
                }
                if !diff.headersAdded.isEmpty {
                    Section("Header baru (\(diff.headersAdded.count))") {
                        ForEach(diff.headersAdded, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }
                }
                if !diff.headersRemoved.isEmpty {
                    Section("Header hilang (\(diff.headersRemoved.count))") {
                        ForEach(diff.headersRemoved, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }
                }
                if !diff.headersChanged.isEmpty {
                    Section("Header berubah nilainya (\(diff.headersChanged.count)) — nama saja, nilai tidak ditampilkan") {
                        ForEach(diff.headersChanged, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }
                }
                if !diff.bodiesChanged.isEmpty {
                    Section("Body berubah (\(diff.bodiesChanged.count)) — hash body berbeda, isi tidak ditampilkan") {
                        ForEach(diff.bodiesChanged, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }
                }
                if !diff.tokensAdded.isEmpty {
                    Section("Token baru (\(diff.tokensAdded.count))") {
                        ForEach(diff.tokensAdded, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }
                }
                if !diff.cookiesAdded.isEmpty {
                    Section("Cookie baru (\(diff.cookiesAdded.count))") {
                        ForEach(diff.cookiesAdded, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }
                }
                if !diff.hmacAdded.isEmpty {
                    Section("HMAC baru (\(diff.hmacAdded.count))") {
                        ForEach(diff.hmacAdded, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                    }
                }
            }
            .navigationTitle("Bandingkan dengan baseline")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

/// Cookie pihak ketiga (item 38): domain lain yang memasang cookie di
/// halaman ini — dipakai untuk pelacakan lintas situs.
private struct ThirdPartyCookiesView: View {
    var hostEvents: [ForensicEvent]
    var pageHost: String
    @Environment(\.dismiss) private var dismiss

    private var groups: [(domain: String, names: [String], count: Int)] {
        var map: [String: (names: Set<String>, count: Int)] = [:]
        for e in hostEvents where e.kind == .request {
            let host = URL(string: e.url)?.host ?? ""
            for setCookie in e.resHeaders.filter({ $0.key.lowercased() == "set-cookie" }).map({ $0.value }) {
                let parts = setCookie.split(separator: ";")
                guard let first = parts.first else { continue }
                let name = String(first.split(separator: "=", maxSplits: 1).first ?? "").trimmingCharacters(in: .whitespaces)
                var domain = host
                for attr in parts.dropFirst() {
                    let kv = attr.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 && String(kv[0]).trimmingCharacters(in: .whitespaces).lowercased() == "domain" {
                        domain = String(kv[1]).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    }
                }
                if domain == pageHost || domain.hasSuffix("." + pageHost) || pageHost.hasSuffix("." + domain) { continue }
                var entry = map[domain] ?? (Set(), 0)
                if !name.isEmpty { entry.names.insert(name) }
                entry.count += 1
                map[domain] = entry
            }
        }
        return map.map { (domain: $0.key, names: Array($0.value.names).sorted(), count: $0.value.count) }.sorted(by: { $0.count > $1.count })
    }

    var body: some View {
        NavigationStack {
            List {
                if groups.isEmpty {
                    Text("Tidak ada cookie pihak ketiga — semua cookie dipasang domain halaman ini sendiri.").foregroundStyle(.secondary)
                } else {
                    Text("Domain lain yang memasang cookie di halaman ini (\(groups.count) domain). Cookie pihak ketiga dipakai untuk pelacakan lintas situs.").font(.caption).foregroundStyle(.secondary)
                    ForEach(groups, id: \.domain) { g in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(g.domain).font(.caption).bold()
                            Text(g.names.isEmpty ? "\(g.count)x set-cookie" : g.names.joined(separator: ", ") + " · \(g.count)x").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Cookie pihak ketiga")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

/// Bandingkan dua rekaman (item 39): pilih dua situs, lihat endpoint/
/// token/cookie/HMAC yang muncul atau hilang — pakai ForensicDiff yang
/// sama dengan pembanding baseline.
private struct CompareRecordingsView: View {
    var allEvents: [String: [ForensicEvent]]
    @Environment(\.dismiss) private var dismiss
    @State private var firstHost = ""
    @State private var secondHost = ""

    private var hosts: [String] {
        allEvents.keys.sorted { (allEvents[$0]?.count ?? 0) > (allEvents[$1]?.count ?? 0) }
    }

    private var diff: ForensicDiff? {
        guard !firstHost.isEmpty, !secondHost.isEmpty, firstHost != secondHost else { return nil }
        return ForensicDiff.compute(baseline: allEvents[firstHost] ?? [], current: allEvents[secondHost] ?? [])
    }

    var body: some View {
        NavigationStack {
            List {
                if hosts.count < 2 {
                    Text("Butuh minimal 2 rekaman situs berbeda — rekam dulu di dua situs.").foregroundStyle(.secondary)
                } else {
                    Section("Bandingkan") {
                        Picker("Rekaman pertama", selection: $firstHost) {
                            ForEach(hosts, id: \.self) { h in Text(h + " (\(allEvents[h]?.count ?? 0))").tag(h) }
                        }
                        Picker("Rekaman kedua", selection: $secondHost) {
                            ForEach(hosts, id: \.self) { h in Text(h + " (\(allEvents[h]?.count ?? 0))").tag(h) }
                        }
                        Text("Yang dihitung: endpoint, token, cookie, dan HMAC yang ada di rekaman kedua tapi tidak di pertama (baru), dan sebaliknya (hilang).").font(.caption2).foregroundStyle(.secondary)
                    }
                    if let d = diff {
                        if d.isEmpty {
                            Text("Tidak ada perbedaan — kedua rekaman berisi endpoint, token, cookie, dan HMAC yang sama.")
                                .foregroundStyle(.secondary)
                        }
                        if !d.endpointsAdded.isEmpty {
                            Section("Endpoint baru di \(secondHost) (\(d.endpointsAdded.count))") {
                                ForEach(d.endpointsAdded, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                            }
                        }
                        if !d.endpointsRemoved.isEmpty {
                            Section("Endpoint hilang dari \(firstHost) (\(d.endpointsRemoved.count))") {
                                ForEach(d.endpointsRemoved, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                            }
                        }
                        if !d.tokensAdded.isEmpty {
                            Section("Token baru (\(d.tokensAdded.count))") {
                                ForEach(d.tokensAdded, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                            }
                        }
                        if !d.cookiesAdded.isEmpty {
                            Section("Cookie baru (\(d.cookiesAdded.count))") {
                                ForEach(d.cookiesAdded, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                            }
                        }
                        if !d.hmacAdded.isEmpty {
                            Section("HMAC baru (\(d.hmacAdded.count))") {
                                ForEach(d.hmacAdded, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Bandingkan dua rekaman")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
            .onAppear {
                if firstHost.isEmpty { firstHost = hosts.first ?? "" }
                if secondHost.isEmpty { secondHost = hosts.dropFirst().first ?? "" }
            }
        }
    }
}

/// Replay berurutan dengan jeda (item 44): kirim ulang semua request
/// situs ini satu per satu, dengan jeda antar request (throttle) —
/// meniru trafik manusia dan menghindari rate limit.
private struct SequentialReplayView: View {
    var hostEvents: [ForensicEvent]
    @Environment(\.dismiss) private var dismiss
    @State private var delaySeconds = 2
    @State private var running = false
    @State private var results: [(id: UUID, line: String)] = []

    private var requests: [ForensicEvent] {
        Array(hostEvents.filter { $0.kind == .request }.prefix(20))
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Pengaturan") {
                    Picker("Jeda antar request", selection: $delaySeconds) {
                        Text("Tanpa jeda").tag(0)
                        Text("1 detik").tag(1)
                        Text("2 detik").tag(2)
                        Text("5 detik").tag(5)
                        Text("10 detik").tag(10)
                    }
                    Text("Maksimal 20 request pertama dari rekaman ini (\(hostEvents.filter { $0.kind == .request }.count) request total). Header dan body dikirim apa adanya seperti yang terekam.").font(.caption2).foregroundStyle(.secondary)
                    Button(running ? "Berjalan…" : "Mulai replay \(requests.count) request") {
                        running = true
                        results = []
                        Task {
                            for e in requests {
                                let line = await sendOne(e)
                                await MainActor.run { results.append((e.id, line)) }
                                if delaySeconds > 0 {
                                    try? await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
                                }
                            }
                            await MainActor.run { running = false }
                        }
                    }
                    .disabled(running || requests.isEmpty)
                }
                if !results.isEmpty {
                    Section("Hasil (\(results.count)/\(requests.count))") {
                        ForEach(results, id: \.id) { r in
                            Text(r.line).font(.caption2).textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("Replay berurutan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }

    private func sendOne(_ e: ForensicEvent) async -> String {
        guard let url = URL(string: e.url) else { return "URL tidak valid: " + e.url }
        var req = URLRequest(url: url)
        req.httpMethod = e.method.isEmpty ? "GET" : e.method.uppercased()
        for (k, v) in e.reqHeaders { req.setValue(v, forHTTPHeaderField: k) }
        if !e.reqBody.isEmpty { req.httpBody = Data(e.reqBody.utf8) }
        let started = Date()
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return "HTTP \(status) · \(ms) ms · \(data.count) byte — " + e.method.uppercased() + " " + e.url
        } catch {
            return "Gagal — " + e.method.uppercased() + " " + e.url + " (" + error.localizedDescription + ")"
        }
    }
}

/// Statistik rekaman (item 46): jumlah per jenis event, situs teratas,
/// dan endpoint tersering — ringkasan cepat isi rekaman.
private struct RecordingStatsView: View {
    var allEvents: [String: [ForensicEvent]]
    @Environment(\.dismiss) private var dismiss

    private var events: [ForensicEvent] { allEvents.values.flatMap { $0 } }

    private var byKind: [(String, Int)] {
        let grouped = Dictionary(grouping: events, by: { $0.kind.rawValue })
        return grouped.map { ($0.key, $0.value.count) }.sorted(by: { $0.1 > $1.1 })
    }

    private var byHost: [(String, Int)] {
        allEvents.map { ($0.key, $0.value.count) }.sorted(by: { $0.1 > $1.1 })
    }

    private var topEndpoints: [(String, Int)] {
        let reqs = events.filter { $0.kind == .request }
        let grouped = Dictionary(grouping: reqs, by: { e in
            e.method.uppercased() + " " + (URL(string: e.url)?.host ?? "") + (URL(string: e.url)?.path ?? "")
        })
        return Array(grouped.map { ($0.key, $0.value.count) }.sorted(by: { $0.1 > $1.1 }).prefix(10))
    }

    private var tokenCount: Int { events.reduce(0) { $0 + $1.tokens.count } }

    /// Pola (item 7): 10 request terlambat, 10 body terbesar, dan
    /// request identik yang berulang (method + URL, ≥3x).
    private var slowest: [(String, Int)] {
        let reqs = events.filter { $0.kind == .request }
        var rows: [(String, Int)] = []
        for e in reqs {
            let u = URL(string: e.url)
            let key = e.method.uppercased() + " " + (u?.host ?? "") + (u?.path ?? "")
            rows.append((key, e.durationMs))
        }
        rows.sort { $0.1 > $1.1 }
        return Array(rows.prefix(10))
    }

    private var largest: [(String, Int)] {
        let reqs = events.filter { $0.kind == .request }
        var rows: [(String, Int)] = []
        for e in reqs {
            let u = URL(string: e.url)
            let key = e.method.uppercased() + " " + (u?.host ?? "") + (u?.path ?? "")
            rows.append((key, e.reqBody.utf8.count + e.resBody.utf8.count))
        }
        rows.sort { $0.1 > $1.1 }
        return Array(rows.prefix(10))
    }

    private var repeated: [(String, Int)] {
        let reqs = events.filter { $0.kind == .request }
        let grouped = Dictionary(grouping: reqs, by: { $0.method.uppercased() + " " + $0.url })
        return grouped.map { ($0.key, $0.value.count) }.filter { $0.1 >= 3 }.sorted { $0.1 > $1.1 }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Ringkasan") {
                    Text("Total \(events.count) event · \(allEvents.count) situs · \(tokenCount) token ditemukan").font(.caption)
                    if let first = events.min(by: { $0.time < $1.time }), let last = events.max(by: { $0.time < $1.time }) {
                        let tf: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
                        Text("Rentang: " + tf.string(from: first.time) + " – " + tf.string(from: last.time)).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Section("Per jenis event") {
                    ForEach(byKind, id: \.0) { k, c in
                        HStack { Text(k).font(.caption); Spacer(); Text(String(c)).font(.caption).bold() }
                    }
                }
                Section("Situs teratas") {
                    ForEach(byHost.prefix(10), id: \.0) { h, c in
                        HStack { Text(h).font(.caption); Spacer(); Text(String(c)).font(.caption).bold() }
                    }
                }
                Section("Endpoint tersering") {
                    if topEndpoints.isEmpty {
                        Text("(belum ada request)").foregroundStyle(.secondary)
                    }
                    ForEach(topEndpoints, id: \.0) { ep, c in
                        HStack(alignment: .top) { Text(ep).font(.caption).textSelection(.enabled); Spacer(); Text("\(c)x").font(.caption).bold() }
                    }
                }
                Section("Pola — 10 request terlambat") {
                    if slowest.isEmpty { Text("(belum ada request)").foregroundStyle(.secondary) }
                    ForEach(slowest, id: \.0) { ep, ms in
                        HStack(alignment: .top) { Text(ep).font(.caption).textSelection(.enabled); Spacer(); Text("\(ms) ms").font(.caption).bold() }
                    }
                }
                Section("Pola — 10 body terbesar") {
                    if largest.isEmpty { Text("(belum ada request)").foregroundStyle(.secondary) }
                    ForEach(largest, id: \.0) { ep, bytes in
                        HStack(alignment: .top) { Text(ep).font(.caption).textSelection(.enabled); Spacer(); Text("\(bytes) B").font(.caption).bold() }
                    }
                }
                Section("Pola — request identik berulang (≥3x)") {
                    if repeated.isEmpty { Text("(tidak ada pengulangan)").foregroundStyle(.secondary) }
                    ForEach(repeated, id: \.0) { ep, c in
                        HStack(alignment: .top) { Text(ep).font(.caption).textSelection(.enabled); Spacer(); Text("\(c)x").font(.caption).bold() }
                    }
                }
            }
            .navigationTitle("Statistik rekaman")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

// MARK: - v1.0.98: Intercept & Breakpoint UI

private struct InterceptRulesView: View {
    @ObservedObject var session: BrowserSession
    @Environment(\.dismiss) private var dismiss
    @State private var editingRule: InterceptRule? = nil

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("Intercept aktif", isOn: $session.interceptEnabled)
                        .onChange(of: session.interceptEnabled) { _ in
                            session.saveInterceptRules()
                            session.applyInterceptRules()
                        }
                    Text("Berlaku untuk fetch/XHR di halaman yang sedang dibuka. Navigasi, gambar, dan skrip tidak bisa di-intercept. Ganti respons hanya berlaku untuk fetch. Breakpoint menahan request sampai 60 detik lalu lanjut otomatis. Master switch ini mati lagi saat app ditutup — sengaja, supaya tidak ada rule yang diam-diam memblokir.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Section("Rule (\(session.interceptRules.count))") {
                    if session.interceptRules.isEmpty {
                        Text("Belum ada rule. Ketuk Tambah untuk membuat yang pertama — mis. blokir tracker, atau tahan request yang membawa token.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(session.interceptRules) { rule in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.name).font(.subheadline)
                                Text(rule.modeLabel + " · " + (rule.mode == .intercept ? rule.actionLabel : "tahan & tunggu keputusan")).font(.caption2).foregroundStyle(.secondary)
                                Text("URL mengandung: " + rule.match).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                                if rule.mode == .intercept && !rule.value.isEmpty {
                                    Text("→ " + rule.value).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { rule.enabled },
                                set: { v in
                                    if let i = session.interceptRules.firstIndex(where: { $0.id == rule.id }) {
                                        session.interceptRules[i].enabled = v
                                        session.saveInterceptRules()
                                        session.applyInterceptRules()
                                    }
                                }
                            ))
                            .labelsHidden()
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { editingRule = rule }
                    }
                    .onDelete { offsets in
                        session.interceptRules.remove(atOffsets: offsets)
                        session.saveInterceptRules()
                        session.applyInterceptRules()
                    }
                }
            }
            .navigationTitle("Intercept & Breakpoint")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Tambah") { editingRule = InterceptRule(name: "", match: "") }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Selesai") { dismiss() }
                }
            }
            .sheet(item: $editingRule) { rule in
                AddInterceptRuleView(session: session, rule: rule)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
        }
    }
}

private struct AddInterceptRuleView: View {
    @ObservedObject var session: BrowserSession
    var rule: InterceptRule
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var match: String
    @State private var mode: InterceptMode
    @State private var action: InterceptAction
    @State private var value: String
    @State private var header: String
    @State private var enabled: Bool

    init(session: BrowserSession, rule: InterceptRule) {
        self.session = session
        self.rule = rule
        _name = State(initialValue: rule.name)
        _match = State(initialValue: rule.match)
        _mode = State(initialValue: rule.mode)
        _action = State(initialValue: rule.action)
        _value = State(initialValue: rule.value)
        _header = State(initialValue: rule.header)
        _enabled = State(initialValue: rule.enabled)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Rule") {
                    TextField("Nama (mis. Blokir tracker)", text: $name)
                    TextField("URL mengandung…", text: $match).autocapitalization(.none).autocorrectionDisabled()
                    Picker("Mode", selection: $mode) {
                        Text("Intercept — jalan otomatis").tag(InterceptMode.intercept)
                        Text("Breakpoint — tahan & tanya dulu").tag(InterceptMode.breakpoint)
                    }
                    Toggle("Aktif", isOn: $enabled)
                }
                if mode == .intercept {
                    Section("Aksi") {
                        Picker("Aksi", selection: $action) {
                            Text("Blokir request").tag(InterceptAction.block)
                            Text("Ganti URL").tag(InterceptAction.replaceURL)
                            Text("Set header").tag(InterceptAction.setHeader)
                            Text("Ganti body").tag(InterceptAction.replaceBody)
                            Text("Ganti respons (fetch saja)").tag(InterceptAction.replaceResponse)
                        }
                        if action == .replaceURL {
                            TextField("URL baru (lengkap)", text: $value).autocapitalization(.none).autocorrectionDisabled()
                        }
                        if action == .setHeader {
                            TextField("Nama header", text: $header).autocapitalization(.none).autocorrectionDisabled()
                            TextField("Nilai header", text: $value).autocapitalization(.none).autocorrectionDisabled()
                        }
                        if action == .replaceBody {
                            Text("Body baru").font(.caption).foregroundStyle(.secondary)
                            TextEditor(text: $value).font(.system(.caption, design: .monospaced)).frame(minHeight: 80)
                        }
                        if action == .replaceResponse {
                            Text("Respons pengganti").font(.caption).foregroundStyle(.secondary)
                            TextEditor(text: $value).font(.system(.caption, design: .monospaced)).frame(minHeight: 80)
                        }
                    }
                } else {
                    Section {
                        Text("Request yang cocok ditahan sampai 60 detik. Lu bisa lihat isinya, ubah URL/header/body, lalu Lanjutkan atau Batalkan dari sheet yang muncul.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(rule.name.isEmpty ? "Rule baru" : "Edit rule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Simpan") { save(); dismiss() }.disabled(name.isEmpty || match.isEmpty)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Batal") { dismiss() }
                }
            }
        }
    }

    private func save() {
        var r = rule
        r.name = name
        r.match = match
        r.mode = mode
        r.action = action
        r.value = value
        r.header = header
        r.enabled = enabled
        if let i = session.interceptRules.firstIndex(where: { $0.id == r.id }) {
            session.interceptRules[i] = r
        } else {
            session.interceptRules.append(r)
        }
        session.saveInterceptRules()
        session.applyInterceptRules()
    }
}

private struct BreakpointSheet: View {
    var event: ForensicEvent
    @ObservedObject var session: BrowserSession
    @Environment(\.dismiss) private var dismiss
    @State private var url: String
    @State private var headersText: String
    @State private var bodyText: String

    init(event: ForensicEvent, session: BrowserSession) {
        self.event = event
        self.session = session
        _url = State(initialValue: event.url)
        _headersText = State(initialValue: event.reqHeaders.sorted(by: { $0.key < $1.key }).map { $0.key + ": " + $0.value }.joined(separator: "\n"))
        _bodyText = State(initialValue: event.reqBody)
    }

    private func parseHeaders() -> [String: String] {
        var out: [String: String] = [:]
        for line in headersText.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            out[String(parts[0]).trimmingCharacters(in: .whitespaces)] = String(parts[1]).trimmingCharacters(in: .whitespaces)
        }
        return out
    }

    /// Headers whose value changed (or that are new) — only these are
    /// re-set on an XHR, so unchanged headers are never sent twice.
    private func changedHeaders() -> [String: String] {
        let edited = parseHeaders()
        var out: [String: String] = [:]
        for (k, v) in edited where event.reqHeaders[k] != v { out[k] = v }
        return out
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Request ditahan — " + event.message) {
                    Text(event.method + " " + event.url).font(.caption).foregroundStyle(.secondary)
                    Text("Dilepas otomatis setelah 60 detik bila tidak ada keputusan.").font(.caption2).foregroundStyle(.secondary)
                }
                Section("Bisa diedit sebelum dilepas") {
                    TextField("URL", text: $url).autocapitalization(.none).autocorrectionDisabled()
                    Text("Header (satu per baris, format Kunci: Nilai)").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $headersText).font(.system(.caption, design: .monospaced)).frame(minHeight: 90)
                    Text("Body").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $bodyText).font(.system(.caption, design: .monospaced)).frame(minHeight: 90)
                }
                Section {
                    Button("Lanjutkan") {
                        session.resolveBreakpoint(event, action: "continue", newURL: url == event.url ? nil : url, newHeaders: parseHeaders(), newBody: bodyText, changedHeaders: changedHeaders())
                        dismiss()
                    }
                    Button("Batalkan request") {
                        session.resolveBreakpoint(event, action: "cancel", newURL: nil, newHeaders: nil, newBody: nil)
                        dismiss()
                    }
                    .foregroundStyle(.red)
                }
            }
            .navigationTitle("Breakpoint")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

// MARK: - v1.0.100: Pindai DRM UI

private struct DrmScanView: View {
    var result: BrowserSession.DrmScanResult?
    var eme: BrowserSession.EmeScanResult?
    var swEme: [BrowserSession.EmeScanResult.Finding]?
    var body: some View {
        NavigationStack {
            List {
                Section("Dukungan DRM perangkat ini") {
                    if let r = result {
                        let names = [("widevine", "Widevine"), ("fairplay", "FairPlay"), ("playready", "PlayReady"), ("clearkey", "ClearKey")]
                        ForEach(names, id: \.0) { key, label in
                            HStack {
                                Text(label)
                                Spacer()
                                Text(r.support[key] == true ? "Didukung ✓" : "Tidak didukung").foregroundStyle(r.support[key] == true ? .green : .secondary)
                            }
                        }
                        Text("iOS hanya mendukung FairPlay (Widevine/PlayReady tidak ada di iPhone).").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text("Pindai gagal — buka halaman dulu, lalu coba lagi.").foregroundStyle(.secondary)
                    }
                }
                Section("Video di halaman (\(result?.videos.count ?? 0))") {
                    if let videos = result?.videos, !videos.isEmpty {
                        ForEach(Array(videos.enumerated()), id: \.offset) { _, v in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(v.src.isEmpty ? "(tanpa src)" : v.src).font(.caption).lineLimit(2).textSelection(.enabled)
                                Text(v.hasMediaKeys ? "DRM aktif" + (v.keySystem.isEmpty ? "" : " · " + v.keySystem) : "Belum ada MediaKeys (belum diputar / tidak ter-DRM)").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text("Tidak ada elemen <video>/<audio> di halaman ini.").foregroundStyle(.secondary)
                    }
                }
                Section("Konfigurasi EME di skrip halaman") {
                    if let items = eme?.found, !items.isEmpty {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, f in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.system).font(.caption).bold()
                                Text(f.source).font(.caption2).foregroundStyle(.secondary)
                                Text(f.snippet).font(.caption2).lineLimit(3).textSelection(.enabled)
                            }
                        }
                    } else {
                        Text("Tidak ada jejak EME (requestMediaKeySystemAccess / keySystem / skd://) di skrip inline halaman ini. Skrip eksternal tidak dipindai di sini.").foregroundStyle(.secondary)
                    }
                }
                Section("EME di service worker") {
                    if let items = swEme, !items.isEmpty {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, f in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.system).font(.caption).bold()
                                Text(f.source).font(.caption2).foregroundStyle(.secondary)
                                Text(f.snippet).font(.caption2).lineLimit(3).textSelection(.enabled)
                            }
                        }
                    } else {
                        Text("Tidak ada service worker terdaftar di halaman ini, atau skripnya tidak mengandung jejak EME.").foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Pindai DRM")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
// MARK: - v1.0.100: Timeline & Diagnosis DRM (item 5 + 12)

private struct DrmTimelineView: View {
    var allEvents: [ForensicEvent]
    var activeHost: String
    @State private var psshExports: [String: URL] = [:]

    private static func gapText(_ s: TimeInterval) -> String {
        let total = Int(s)
        if total >= 3600 { return String(total / 3600) + " jam " + String((total % 3600) / 60) + " mnt" }
        if total >= 60 { return String(total / 60) + " mnt " + String(total % 60) + " dtk" }
        return String(total) + " dtk"
    }
    var body: some View {
        NavigationStack {
            List {
                diagnosisSection
                graphSection
                licenseStatusSection
                licenseRefreshSection
                perSiteSection
                psshSection
                allEventsSection
            }
            .navigationTitle("Timeline DRM")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder private var diagnosisSection: some View {
        Section("Diagnosis DRM — " + activeHost) {
            let diag = WebForensics.diagnoseDRM(hostEvents: allEvents.filter { (URL(string: $0.url)?.host ?? "web") == activeHost })
            ForEach(Array(diag.enumerated()), id: \.offset) { _, d in
                HStack(alignment: .top, spacing: 8) {
                    Text(d.level == "error" ? "ERROR" : d.level == "warning" ? "PERINGATAN" : "OK").font(.caption2).bold().foregroundStyle(d.level == "error" ? .red : d.level == "warning" ? .orange : .green)
                    Text(d.text).font(.caption)
                }
            }
        }
    }

    @ViewBuilder private var graphSection: some View {
        Section("Grafik timeline DRM") {
            DrmGraphView(events: allEvents.filter { (URL(string: $0.url)?.host ?? "web") == activeHost })
        }
    }

    @ViewBuilder private var licenseStatusSection: some View {
        Section("Status lisensi — " + activeHost) {
            let hostEvents = allEvents.filter { (URL(string: $0.url)?.host ?? "web") == activeHost }
            let licReqs = hostEvents.filter { $0.kind == .request && $0.drmLicense }
            let keyEvents = hostEvents.filter { $0.kind == .drm && $0.algo == "keystatus" }
            if licReqs.isEmpty {
                Text("Belum ada request server lisensi yang tertangkap di situs ini.").foregroundStyle(.secondary)
            } else {
                let first = licReqs.min(by: { $0.time < $1.time })!
                let age = Int(Date().timeIntervalSince(first.time) / 60)
                Text("Lisensi pertama diambil " + String(age) + " menit lalu · " + String(licReqs.count) + " request lisensi").font(.caption)
                if let last = keyEvents.last {
                    Text("Status kunci terakhir: " + String(last.message.split(separator: "\n").first ?? "")).font(.caption2).foregroundStyle(.secondary)
                }
                if keyEvents.contains(where: { $0.message.lowercased().contains("expired") }) {
                    Text("Ada kunci yang KEDALUWARSA — video bisa berhenti saat kunci itu dipakai. Durasi pasti lisensi tersimpan di dalam respons lisensi (biner) dan tidak bisa dibaca langsung.").font(.caption2).foregroundStyle(.orange)
                }
            }
        }
    }

    @ViewBuilder private var licenseRefreshSection: some View {
        Section("Refresh lisensi — " + activeHost) {
            let licReqs = allEvents.filter { (URL(string: $0.url)?.host ?? "web") == activeHost && $0.kind == .request && $0.drmLicense }.sorted(by: { $0.time < $1.time })
            if licReqs.isEmpty {
                Text("Belum ada request server lisensi yang tertangkap di situs ini.").foregroundStyle(.secondary)
            } else {
                let tf: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
                ForEach(Array(licReqs.enumerated()), id: \.offset) { i, r in
                    licenseRefreshRow(i: i, r: r, licReqs: licReqs, tf: tf)
                }
            }
        }
    }

    @ViewBuilder private func licenseRefreshRow(i: Int, r: ForensicEvent, licReqs: [ForensicEvent], tf: DateFormatter) -> some View {
        let title = "\(tf.string(from: r.time)) · \(r.method) \(URL(string: r.url)?.host ?? r.url)"
        let gap: TimeInterval? = i > 0 ? r.time.timeIntervalSince(licReqs[i - 1].time) : nil
        let sub = gap.map { "jeda \(Self.gapText($0)) dari lisensi sebelumnya" } ?? "lisensi pertama di rekaman ini"
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).bold()
            Text(sub).font(.caption2).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var perSiteSection: some View {
        Section("DRM per situs (sesi ini)") {
            let byHost = Dictionary(grouping: allEvents.filter { $0.kind == .drm }, by: { URL(string: $0.url)?.host ?? "web" })
            ForEach(byHost.keys.sorted(), id: \.self) { h in
                perSiteRow(h: h, evs: byHost[h] ?? [])
            }
        }
    }

    @ViewBuilder private func perSiteRow(h: String, evs: [ForensicEvent]) -> some View {
        let systems = Array(Set(evs.map { $0.keyInfo }.filter { !$0.isEmpty })).sorted()
        let kids = Array(Set(evs.flatMap { $0.drmKids })).sorted()
        let systemsText = systems.isEmpty ? "—" : systems.joined(separator: ", ")
        let kidsText = kids.isEmpty ? "" : " · KID: \(kids.joined(separator: ", "))"
        let detail = "Sistem: \(systemsText) · \(evs.count) event\(kidsText)"
        VStack(alignment: .leading, spacing: 2) {
            Text(h).font(.caption).bold()
            Text(detail).font(.caption2).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var psshSection: some View {
        Section("PSSH mentah tersimpan (basis data)") {
            let db = WebForensics.loadDrmPssh()
            if db.isEmpty {
                Text("Belum ada pssh tersimpan — pssh dari generateRequest tercatat otomatis per KID.").foregroundStyle(.secondary)
            } else {
                ForEach(db.keys.sorted(), id: \.self) { h in
                    let perHost = db[h] ?? [:]
                    ForEach(perHost.keys.sorted(), id: \.self) { kid in
                        psshRow(h: h, kid: kid, entry: perHost[kid])
                    }
                }
            }
        }
    }

    @ViewBuilder private func psshRow(h: String, kid: String, entry: WebForensics.DrmPsshEntry?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(h + " · " + kid).font(.caption).bold()
            Text((entry?.system ?? "") + " · pssh " + String((entry?.hex ?? "").prefix(64)) + ((entry?.hex ?? "").count > 64 ? "…" : "")).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            Button("Ekspor .pssh") {
                guard let hex = entry?.hex, let data = Data(hexString: hex) else { return }
                let safeKid = kid.replacingOccurrences(of: "/", with: "-")
                let url = DownloadStore.downloadsDirectory().appendingPathComponent("pssh-" + safeKid + ".pssh")
                try? data.write(to: url)
                psshExports[kid] = url
            }
            .font(.caption2)
            if let u = psshExports[kid] { ShareLink("Bagikan .pssh", item: u).font(.caption2) }
        }
    }

    @ViewBuilder private var allEventsSection: some View {
        Section("Semua event DRM (\(allEvents.filter { $0.kind == .drm }.count))") {
            let drm = allEvents.filter { $0.kind == .drm }.sorted(by: { $0.time > $1.time })
            ForEach(drm) { e in
                VStack(alignment: .leading, spacing: 2) {
                    Text((URL(string: e.url)?.host ?? "") + " · " + e.algo).font(.caption).bold()
                    Text(String(e.message.split(separator: "\n").first ?? "")).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }

}// MARK: - v1.0.100: Grafik timeline DRM (item 26)

private struct DrmGraphView: View {
    var events: [ForensicEvent]
    var body: some View {
        let drm = events.filter { $0.kind == .drm }.sorted(by: { $0.time < $1.time })
        if drm.isEmpty {
            Text("Belum ada event DRM di situs ini.").foregroundStyle(.secondary)
        } else {
            let start = drm.first!.time
            let end = drm.last!.time
            let span = max(end.timeIntervalSince(start), 1)
            let lanes = ["keysystem", "generateRequest", "license", "keystatus", "lain"]
            VStack(alignment: .leading, spacing: 4) {
                DrmGraphCanvas(drm: drm, start: start, span: span, lanes: lanes)
                Text("Rentang: " + String(format: "%.1f", span) + " detik · " + String(drm.count) + " event").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}// MARK: - v1.0.98: Secret scanner UI

private struct DrmGraphCanvas: View {
    var drm: [ForensicEvent]
    var start: Date
    var span: TimeInterval
    var lanes: [String]

    var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                for (li, lane) in lanes.enumerated() {
                    let y = 12 + Double(li) * 22
                    ctx.stroke(Path { p in p.move(to: CGPoint(x: 8, y: y)); p.addLine(to: CGPoint(x: size.width - 8, y: y)) }, with: .color(.gray.opacity(0.25)), lineWidth: 1)
                    ctx.draw(Text(lane).font(.caption2).foregroundColor(.secondary), at: CGPoint(x: 8, y: y - 9), anchor: .leading)
                }
                for e in drm {
                    let lane = e.algo == "keysystem" ? 0 : (e.algo == "cenc" || e.algo == "generateRequest") ? 1 : (e.algo == "license" || e.algo == "license-response") ? 2 : e.algo == "keystatus" ? 3 : 4
                    let x = 8 + (e.time.timeIntervalSince(start) / span) * (size.width - 16)
                    let y = 12 + Double(lane) * 22
                    let color: Color = lane == 0 ? .blue : lane == 1 ? .purple : lane == 2 ? .orange : lane == 3 ? .green : .gray
                    ctx.fill(Path(ellipseIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8)), with: .color(color))
                }
            }
        }
        .frame(height: 130)
    }
}

private struct SecretScanView: View {
    var findings: [SecretFinding]
    @Environment(\.dismiss) private var dismiss
    @State private var copiedID: UUID? = nil

    private var grouped: [(String, [SecretFinding])] {
        var order: [String] = []
        var map: [String: [SecretFinding]] = [:]
        for f in findings {
            if map[f.file] == nil { order.append(f.file) }
            map[f.file, default: []].append(f)
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    var body: some View {
        NavigationStack {
            List {
                if findings.isEmpty {
                    Text("Tidak ada secret yang ketemu di script halaman ini. Pola yang dicari: AWS/GitHub/OpenAI/Google/Slack/Stripe/SendGrid key, private key, JWT, Bearer, dan assignment api_key/secret/password.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("\(findings.count) temuan di \(grouped.count) file. Nilai yang ditampilkan terpotong; ketuk Salin untuk nilai lengkapnya.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(grouped, id: \.0) { file, items in
                        Section(file) {
                            ForEach(items) { f in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(f.pattern).font(.caption).bold()
                                        Text(f.severity).font(.caption2).foregroundStyle(f.severity == "Tinggi" ? .red : .orange)
                                        Spacer()
                                        Text("baris \(f.line)").font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Text(f.value).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                                    if !f.context.isEmpty {
                                        Text(f.context).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    Button(copiedID == f.id ? "Disalin ✓" : "Salin nilai") {
                                        UIPasteboard.general.string = f.value
                                        copiedID = f.id
                                    }
                                    .font(.caption2)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Secret di JS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

// MARK: - v1.0.98: Call graph UI

private struct CallGraphView: View {
    var events: [ForensicEvent]
    @Environment(\.dismiss) private var dismiss
    @State private var selected: String? = nil

    private let rowHeight: CGFloat = 44
    private let leftWidth: CGFloat = 150
    private let rightWidth: CGFloat = 150
    private let gap: CGFloat = 60

    var body: some View {
        NavigationStack {
            let graph = CallGraph.build(from: events)
            let height = max(CGFloat(max(graph.scripts.count, graph.endpoints.count)) * rowHeight + 20, 120)
            ScrollView([.horizontal, .vertical]) {
                if graph.edges.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "point.3.connected.trianglepath.dotted").font(.largeTitle).foregroundStyle(.secondary)
                        Text("Belum ada request dengan pemanggil yang terlacak. Rekam dulu saat halaman memanggil API, lalu buka peta ini lagi.")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 32)
                    }
                    .frame(width: 340, height: 300)
                } else {
                    ZStack(alignment: .topLeading) {
                        Canvas { context, _ in
                            for edge in graph.edges {
                                guard let fi = graph.scripts.firstIndex(where: { $0.id == edge.from }),
                                      let ti = graph.endpoints.firstIndex(where: { $0.id == edge.to }) else { continue }
                                let y1 = 10 + CGFloat(fi) * rowHeight + rowHeight / 2
                                let y2 = 10 + CGFloat(ti) * rowHeight + rowHeight / 2
                                let highlighted = selected == nil || selected == edge.from || selected == edge.to
                                var path = Path()
                                path.move(to: CGPoint(x: leftWidth + 4, y: y1))
                                path.addCurve(to: CGPoint(x: leftWidth + gap - 4, y: y2),
                                              control1: CGPoint(x: leftWidth + gap / 2, y: y1),
                                              control2: CGPoint(x: leftWidth + gap / 2, y: y2))
                                context.stroke(path, with: .color(highlighted ? (selected == nil ? Color.blue.opacity(0.45) : Color.orange) : Color.gray.opacity(0.15)), lineWidth: highlighted ? 2 : 1)
                            }
                        }
                        .frame(width: leftWidth + gap + rightWidth, height: height)
                        ForEach(Array(graph.scripts.enumerated()), id: \.element.id) { i, node in
                            Button {
                                selected = (selected == node.id) ? nil : node.id
                            } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(node.label).font(.caption).bold().lineLimit(1)
                                    Text(node.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .frame(width: leftWidth - 8, alignment: .leading)
                                .padding(4)
                                .background(selected == node.id ? Color.orange.opacity(0.18) : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .position(x: leftWidth / 2, y: 10 + CGFloat(i) * rowHeight + rowHeight / 2)
                        }
                        ForEach(Array(graph.endpoints.enumerated()), id: \.element.id) { i, node in
                            Button {
                                selected = (selected == node.id) ? nil : node.id
                            } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(node.label).font(.caption).bold().lineLimit(1)
                                    Text(node.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .frame(width: rightWidth - 8, alignment: .leading)
                                .padding(4)
                                .background(selected == node.id ? Color.orange.opacity(0.18) : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .position(x: leftWidth + gap + rightWidth / 2, y: 10 + CGFloat(i) * rowHeight + rowHeight / 2)
                        }
                    }
                    .frame(width: leftWidth + gap + rightWidth, height: height)
                }
            }
            .navigationTitle("Peta Panggilan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

/// Waterfall timing (v1.0.99): resource bars from a PerfSnapshot.
private struct WaterfallView: View {
    var snapshot: PerfSnapshot
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let nav = snapshot.navigation {
                    Section("Navigasi") {
                        Text("Total \(nav.dur) ms · DOMContentLoaded \(nav.dcl) ms · load \(nav.load) ms · transfer \(nav.tx) B").font(.caption2)
                    }
                }
                Section("Resource (\(snapshot.resources.count))") {
                    let maxDur = max(snapshot.resources.map { $0.dur }.max() ?? 1, 1)
                    ForEach(snapshot.resources.sorted(by: { $0.start < $1.start }), id: \.name) { r in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(URL(string: r.name)?.lastPathComponent ?? r.name).font(.caption2).lineLimit(1).textSelection(.enabled)
                            HStack(spacing: 4) {
                                Text(r.type).font(.caption2).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                                Rectangle().fill(Color.accentColor).frame(width: max(2, CGFloat(r.dur) / CGFloat(maxDur) * 160), height: 8).cornerRadius(4)
                                Text("\(r.dur) ms").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Waterfall")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

/// Third-party tracker map (v1.0.99): which outside hosts got requests.
private struct TrackerMapView: View {
    var hostEvents: [ForensicEvent]
    var pageHost: String
    @Environment(\.dismiss) private var dismiss

    private var thirdParty: [(host: String, count: Int, samples: [String])] {
        var map: [String: (count: Int, samples: [String])] = [:]
        for e in hostEvents where e.kind == .request {
            guard let host = URL(string: e.url)?.host, host != pageHost else { continue }
            var entry = map[host] ?? (0, [])
            entry.count += 1
            let path = URL(string: e.url)?.path ?? e.url
            if entry.samples.count < 3 && !entry.samples.contains(path) { entry.samples.append(path) }
            map[host] = entry
        }
        return map.map { (host: $0.key, count: $0.value.count, samples: $0.value.samples) }.sorted { $0.count > $1.count }
    }

    var body: some View {
        NavigationStack {
            List {
                if thirdParty.isEmpty {
                    Text("Tidak ada request ke host pihak ketiga di rekaman ini.").foregroundStyle(.secondary)
                } else {
                    ForEach(thirdParty, id: \.host) { t in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.host).font(.caption).bold()
                            Text("\(t.count) request").font(.caption2).foregroundStyle(.secondary)
                            ForEach(t.samples, id: \.self) { s in Text(s).font(.caption2).textSelection(.enabled) }
                        }
                    }
                }
            }
            .navigationTitle("Peta tracker")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

/// Fingerprint profile (v1.0.99): grouped tracking signals the page used.
private struct FingerprintView: View {
    var hostEvents: [ForensicEvent]
    var session: BrowserSession
    @Environment(\.dismiss) private var dismiss
    @State private var raw: BrowserSession.FingerprintResult?
    @State private var scanning = false

    private var groups: [(key: String, count: Int, sample: String)] {
        var order: [String] = []
        var map: [String: (count: Int, sample: String)] = [:]
        for e in hostEvents where e.kind == .track {
            let key = String(e.message.split(separator: "\n").first ?? "pelacak")
            if map[key] == nil { order.append(key) }
            var entry = map[key] ?? (0, e.message)
            entry.count += 1
            map[key] = entry
        }
        return order.map { (key: $0, count: map[$0]?.count ?? 0, sample: map[$0]?.sample ?? "") }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Nilai mentah") {
                    Button(scanning ? "Memindai…" : "Pindai nilai sidik jari") {
                        scanning = true
                        session.scanFingerprint { result in
                            raw = result
                            scanning = false
                        }
                    }
                    .disabled(scanning)
                    if let r = raw {
                        Text("Canvas hash: " + (r.canvasHash.isEmpty ? "—" : r.canvasHash)).font(.caption2).textSelection(.enabled)
                        Text("WebGL renderer: " + (r.webglRenderer.isEmpty ? "—" : r.webglRenderer)).font(.caption2).textSelection(.enabled)
                        Text("WebGL vendor: " + (r.webglVendor.isEmpty ? "—" : r.webglVendor)).font(.caption2).textSelection(.enabled)
                        Text("Font terdeteksi: " + (r.fonts.isEmpty ? "—" : r.fonts)).font(.caption2).textSelection(.enabled)
                        Text("Layar: " + (r.screen.isEmpty ? "—" : r.screen)).font(.caption2)
                        Text("Zona waktu: " + (r.timezone.isEmpty ? "—" : r.timezone) + " (offset " + String(r.timezoneOffset) + " mnt)").font(.caption2)
                        Text("Bahasa: " + (r.language.isEmpty ? "—" : r.language) + (r.languages.isEmpty ? "" : " · " + r.languages)).font(.caption2)
                        Text("User-Agent: " + (r.userAgent.isEmpty ? "—" : r.userAgent)).font(.caption2).textSelection(.enabled)
                        Text("CPU: \(r.hardwareConcurrency) core · RAM: " + String(format: "%.2g", r.deviceMemory) + " GB").font(.caption2)
                        Text("Nilai-nilai ini yang dipakai situs untuk mengenali perangkat — hash canvas yang sama di dua situs berarti situs itu bisa tahu ini perangkat yang sama.").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text("Ketuk tombol di atas untuk menghitung nilai sidik jari halaman ini saat ini.").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if groups.isEmpty {
                    Text("Tidak ada sinyal pelacak yang terekam (canvas/WebGL/font/audio).").foregroundStyle(.secondary)
                } else {
                    ForEach(groups, id: \.key) { g in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(g.key).font(.caption).bold()
                            Text("\(g.count)x").font(.caption2).foregroundStyle(.secondary)
                            Text(String(g.sample.prefix(300))).font(.caption2).textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("Profil sidik jari")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

/// DOM diff over time (v1.0.99): line-level diff between two snapshots.
private struct DomDiffView: View {
    var hostEvents: [ForensicEvent]
    @Environment(\.dismiss) private var dismiss
    @State private var firstIndex = 0
    @State private var secondIndex = 1

    private var snapshots: [ForensicEvent] {
        hostEvents.filter { $0.kind == .dom }.sorted(by: { $0.time < $1.time })
    }

    private func diffLines(_ a: [String], _ b: [String]) -> (added: [String], removed: [String]) {
        let setA = Set(a)
        let setB = Set(b)
        return (Array(setB.subtracting(setA)).sorted(), Array(setA.subtracting(setB)).sorted())
    }

    var body: some View {
        NavigationStack {
            List {
                if snapshots.count < 2 {
                    Text("Butuh minimal 2 snapshot DOM — rekam lebih lama sambil halaman berubah.").foregroundStyle(.secondary)
                } else {
                    Section("Bandingkan") {
                        Picker("Snapshot awal", selection: $firstIndex) {
                            ForEach(snapshots.indices, id: \.self) { i in
                                Text(Self.timeString(snapshots[i].time)).tag(i)
                            }
                        }
                        Picker("Snapshot akhir", selection: $secondIndex) {
                            ForEach(snapshots.indices, id: \.self) { i in
                                Text(Self.timeString(snapshots[i].time)).tag(i)
                            }
                        }
                    }
                    let a = snapshots[min(firstIndex, snapshots.count - 1)].message.components(separatedBy: "\n")
                    let b = snapshots[min(secondIndex, snapshots.count - 1)].message.components(separatedBy: "\n")
                    let d = diffLines(a, b)
                    Section("Ditambah (\(d.added.count))") {
                        if d.added.isEmpty { Text("(tidak ada)").foregroundStyle(.secondary) }
                        ForEach(d.added.prefix(50), id: \.self) { line in
                            Text(line).font(.system(.caption, design: .monospaced)).foregroundStyle(.green).textSelection(.enabled)
                        }
                    }
                    Section("Dihapus (\(d.removed.count))") {
                        if d.removed.isEmpty { Text("(tidak ada)").foregroundStyle(.secondary) }
                        ForEach(d.removed.prefix(50), id: \.self) { line in
                            Text(line).font(.system(.caption, design: .monospaced)).foregroundStyle(.red).textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("DOM diff")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }

    static func timeString(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }
}

/// Sink scan results (v1.0.99), mirroring SecretScanView.
private struct SinkScanView: View {
    var findings: [SinkFinding]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if findings.isEmpty {
                    Text("Tidak ada sink/source berbahaya di script halaman ini.").foregroundStyle(.secondary)
                } else {
                    ForEach(findings) { f in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.kind + " · " + f.file + ":" + String(f.line)).font(.caption).bold()
                            Text(f.snippet).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("Pemindai sink (\(findings.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
        }
    }
}

// MARK: - v1.2.52: sesi rekaman, rule rekam-otomatis, custody log, HAR, JWT penuh

/// Rule rekam-otomatis per host (item 9): host mengandung substring ini
/// -> rekaman mulai sendiri saat navigasi. Pola simpan sama seperti
/// InterceptRule (file JSON di Documents).
struct AutoRecordRule: Identifiable, Codable {
    var id = UUID()
    var host: String
    var enabled = true
}

/// Satu sesi rekaman bernama per host (item 10 + R2-10). Hanya di memori
/// — hilang kalau app di-force-kill (item 2 tidak disetujui).
struct ForensicSession: Identifiable, Codable {
    var id = UUID()
    var name: String
    var host: String
    var startedAt = Date()
    var events: [ForensicEvent]
    var imported = false
}

/// Chain-of-custody log (R2-11): JSONL append-only di Application
/// Support (bukan Documents/Downloads, tidak dibagikan lewat LAN).
/// Tamper-evident, bukan tamper-proof: file-nya tetap bisa dihapus
/// dari luar app.
enum ForensicCustodyLog {
    static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("MJRBrowser", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("mjr-custody-log.jsonl")
    }

    static var deviceModel: String {
        #if os(iOS)
        UIDevice.current.model
        #else
        ProcessInfo.processInfo.operatingSystemVersionString
        #endif
    }

    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    static func append(action: String, host: String, session: String, eventCount: Int) {
        let entry: [String: Any] = [
            "time": ISO8601DateFormatter().string(from: Date()),
            "action": action,
            "host": host,
            "session": session,
            "device": deviceModel,
            "appVersion": appVersion,
            "eventCount": eventCount,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: entry),
              let line = String(data: data, encoding: .utf8),
              let bytes = (line + "\n").data(using: .utf8) else { return }
        let url = fileURL
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                try? handle.write(contentsOf: bytes)
                try? handle.close()
            }
        } else {
            try? bytes.write(to: url, options: .atomic)
        }
    }

    static func entries() -> [String] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init).suffix(200)
    }
}

extension WebForensics {
    /// Parse file HAR menjadi event request (R2-10). Body/header dibatasi
    /// seperti tangkapan live. Token tidak dihitung ulang (butuh konteks
    /// HMAC) — analisis token tetap dari rekaman live.
    static func eventsFromHAR(_ data: Data) -> [ForensicEvent] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let log = obj["log"] as? [String: Any],
              let entries = log["entries"] as? [[String: Any]] else { return [] }
        func headers(_ d: [String: Any]) -> [String: String] {
            var h: [String: String] = [:]
            for item in (d["headers"] as? [[String: Any]] ?? []) {
                if let n = item["name"] as? String, let v = item["value"] as? String { h[n] = v }
            }
            return h
        }
        var out: [ForensicEvent] = []
        for entry in entries {
            guard let req = entry["request"] as? [String: Any], let url = req["url"] as? String else { continue }
            let resp = entry["response"] as? [String: Any] ?? [:]
            let reqBody = (req["postData"] as? [String: Any])?["text"] as? String ?? ""
            let resContent = (resp["content"] as? [String: Any]) ?? [:]
            let resBody = resContent["text"] as? String ?? ""
            let mime = resContent["mimeType"] as? String ?? ""
            var ev = ForensicEvent(
                kind: .request,
                method: req["method"] as? String ?? "GET",
                url: url,
                status: (resp["status"] as? NSNumber)?.intValue ?? 0,
                durationMs: Int((entry["time"] as? NSNumber)?.doubleValue ?? 0),
                reqHeaders: headers(req),
                reqBody: String(reqBody.prefix(4000)),
                resHeaders: headers(resp),
                resBody: String(resBody.prefix(20000)),
                mimeType: mime)
            let lower = url.lowercased()
            if lower.contains("graphql") || ev.reqBody.contains("operationName") || ev.reqBody.contains("\"query\"") {
                ev.isGraphQL = true
                ev.gqlOperation = gqlOperationName(ev.reqBody)
            }
            let ext = URL(string: url)?.pathExtension.lowercased() ?? ""
            ev.isMedia = ["mp4", "mov", "m4v", "webm", "mkv", "ts", "m4a", "mp3"].contains(ext)
                || mime.lowercased().hasPrefix("video/") || mime.lowercased().hasPrefix("audio/")
            out.append(ev)
        }
        return out
    }

    /// Payload JWT lengkap sebagai JSON (R2-6). Nilai klaim yang
    /// polanya seperti secret disamarkan — tidak pernah tampil utuh.
    static func decodeJWTPayload(_ token: String) -> String? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let payloadData = base64URLDecode(String(parts[1])),
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else { return nil }
        let secretKeys = ["token", "secret", "password", "passwd", "pwd", "api_key", "apikey", "auth", "credential", "session", "cookie", "private"]
        func masked(_ v: Any) -> Any {
            if let d = v as? [String: Any] {
                var o: [String: Any] = [:]
                for (k, val) in d {
                    if secretKeys.contains(where: { k.lowercased().contains($0) }) { o[k] = "••• (disamarkan)" }
                    else { o[k] = masked(val) }
                }
                return o
            }
            if let a = v as? [Any] { return a.map { masked($0) } }
            return v
        }
        guard let data = try? JSONSerialization.data(withJSONObject: masked(payload), options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    /// Token JWT utuh pertama yang ditemukan di header/body event
    /// (TokenFinding hanya menyimpan 120 karakter pertama, tidak cukup
    /// untuk decode payload).
    static func firstFullJWT(in event: ForensicEvent) -> String? {
        var candidates: [String] = []
        candidates.append(contentsOf: event.reqHeaders.values)
        candidates.append(contentsOf: event.resHeaders.values)
        candidates.append(event.reqBody)
        candidates.append(event.resBody)
        for c in candidates {
            if decodeJWT(c) != nil { return c }
            for piece in c.split(separator: " ") {
                let t = String(piece).trimmingCharacters(in: CharacterSet(charactersIn: "\"',;"))
                if t.filter({ $0 == "." }).count == 2, decodeJWT(t) != nil { return t }
            }
        }
        return nil
    }
}
