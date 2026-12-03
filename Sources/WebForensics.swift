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
    case request, hmac, key, hash, ws, dom, track, sse, eval, wasm, intercept, webrtc, sw, idb, perf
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
        md += "\n_Dibuat dari rekaman Mister Download Manager — resep ini hanya berlaku untuk sesi sendiri._\n"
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
        return ForensicDiff(
            endpointsAdded: Array(cE.subtracting(bE)).sorted(),
            endpointsRemoved: Array(bE.subtracting(cE)).sorted(),
            tokensAdded: Array(cT.subtracting(bT)).sorted(),
            cookiesAdded: Array(cC.subtracting(bC)).sorted(),
            hmacAdded: Array(cH.subtracting(bH)).sorted())
    }

    var isEmpty: Bool {
        endpointsAdded.isEmpty && endpointsRemoved.isEmpty && tokensAdded.isEmpty && cookiesAdded.isEmpty && hmacAdded.isEmpty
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
    var perf: PerfSnapshot?
}

// MARK: - Hook script

enum WebForensics {
    static let recordFlagOn = "window.__mdmForensicsOn = true; if (window.__mdmForensicsWatchCryptoJS) window.__mdmForensicsWatchCryptoJS(); if (window.__mdmForensicsDomSnapshot) window.__mdmForensicsDomSnapshot(); if (window.__mdmForensicsHookEval) window.__mdmForensicsHookEval(); if (window.__mdmForensicsHookRTC) window.__mdmForensicsHookRTC(); if (window.__mdmForensicsHookIDB) window.__mdmForensicsHookIDB(); if (window.__mdmForensicsSwSnapshot) window.__mdmForensicsSwSnapshot(); if (window.__mdmForensicsPerfSnapshot) window.__mdmForensicsPerfSnapshot();"
    static let recordFlagOff = "window.__mdmForensicsOn = false; if (window.__mdmForensicsUnhookEval) window.__mdmForensicsUnhookEval(); if (window.__mdmForensicsUnhookRTC) window.__mdmForensicsUnhookRTC(); if (window.__mdmForensicsUnhookIDB) window.__mdmForensicsUnhookIDB();"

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
      // ---- Intercept & breakpoint (v1.0.98): rules come from native as
      // window.__mdmInterceptRules (array of {id,name,match,mode,action,
      // value,header,enabled}); __mdmInterceptOn is the master switch.
      // Only fetch/XHR can be intercepted — navigation, images, scripts
      // and WebSocket loads never pass through here.
      var bpSeq = 0;
      var bpPending = {};
      var bpPendingXHR = {};
      function findRule(url, method, kind) {
        try {
          if (!window.__mdmInterceptOn || !window.__mdmInterceptRules) return null;
          for (var r = 0; r < window.__mdmInterceptRules.length; r++) {
            var rule = window.__mdmInterceptRules[r];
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
          if (newUrl) { origOpen.call(p.xhr, p.xhr.__mdmFMethod || 'GET', newUrl); p.xhr.__mdmFURL = newUrl; }
          if (newHeaders) {
            p.xhr.__mdmFReqHeaders = p.xhr.__mdmFReqHeaders || {};
            for (var hk in newHeaders) { origSetHeader.call(p.xhr, hk, newHeaders[hk]); p.xhr.__mdmFReqHeaders[hk] = newHeaders[hk]; }
          }
          origSend.call(p.xhr, (newBody === undefined || newBody === null) ? p.body : newBody);
        } catch (e) {}
      }
      window.__mdmBreakpointResolve = function(id, action, newUrl, newHeaders, newBody, changedHeaders) {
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
      function mdmDoFetch(origArgs, url, method, headers, body, stk, replaceResp) {
        var args = origArgs;
        if (!args) {
          var init = { method: method || 'GET' };
          if (headers) init.headers = headers;
          if (body !== undefined && body !== null && body !== '') init.body = body;
          args = [url, init];
        }
        var dispBody = (typeof body === 'string') ? String(body).slice(0, 4000) : (body ? '[binary]' : '');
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
            post({kind: 'forensic', type: 'request', method: method, url: String(url), status: status, duration: Math.round(performance.now() - start), reqHeaders: headers, reqBody: dispBody, resHeaders: h, resBody: b || '', mime: mime, stack: stk, finalURL: (res.url || String(url)), redirected: !!res.redirected});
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
          if (on()) post({kind: 'forensic', type: 'request', method: method, url: String(url), status: 0, duration: Math.round(performance.now() - start), reqHeaders: headers, reqBody: dispBody, resHeaders: {}, resBody: '', mime: '', stack: stk, finalURL: String(url), redirected: false});
          throw err;
        });
      }
      window.fetch = function mdmForensicFetch() {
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
            return mdmDoFetch(null, d.url, method, d.headers, d.body, stk, null);
          });
        }
        var iRule = findRule(url, method, 'intercept');
        if (iRule) {
          var applied = applyInterceptRule(iRule, url, method, reqHeaders, origBody);
          if (applied.blocked) {
            post({kind: 'forensic', type: 'intercept', method: method, url: String(url), status: 403, message: 'Rule ' + iRule.name + ': diblokir', stack: stk});
            try { return Promise.resolve(new Response('', { status: 403, statusText: 'Blocked by MDM' })); } catch (e8) { return Promise.reject(new Error('Blocked by MDM intercept rule: ' + iRule.name)); }
          }
          if (applied.changed.length) {
            post({kind: 'forensic', type: 'intercept', method: method, url: String(applied.url), status: 0, message: 'Rule ' + iRule.name + ': ' + applied.changed.join(', '), stack: stk});
          }
          var rr = (iRule.action === 'replaceResponse') ? iRule.value : null;
          return mdmDoFetch(null, applied.url, method, applied.headers, applied.body, stk, rr);
        }
        return mdmDoFetch(arguments, url, method, reqHeaders, origBody, stk, null);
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
          post({kind: 'forensic', type: 'request', method: xhr.__mdmFMethod || 'GET', url: String(xhr.__mdmFURL || ''), status: xhr.status || 0, duration: Math.round(performance.now() - start), reqHeaders: xhr.__mdmFReqHeaders || {}, reqBody: reqBody, resHeaders: resHeaders, resBody: resBody, mime: mime, stack: stk, finalURL: (xhr.responseURL || String(xhr.__mdmFURL || '')), redirected: !!(xhr.responseURL && xhr.responseURL !== String(xhr.__mdmFURL || ''))});
        }
        xhr.addEventListener('load', done);
        xhr.addEventListener('error', done);
        var xbpRule = findRule(xhr.__mdmFURL || '', xhr.__mdmFMethod || 'GET', 'breakpoint');
        if (xbpRule) {
          var xbpId = 'bp' + (++bpSeq) + '_' + Date.now();
          bpPendingXHR[xbpId] = { xhr: xhr, body: body, start: start, stk: stk };
          post({kind: 'forensic', type: 'breakpoint', bpId: xbpId, method: xhr.__mdmFMethod || 'GET', url: String(xhr.__mdmFURL || ''), reqHeaders: xhr.__mdmFReqHeaders || {}, reqBody: reqBody, message: xbpRule.name, stack: stk});
          setTimeout(function() { resolveXHRBreakpoint(xbpId, 'continue', null, null, null); }, 60000);
          return;
        }
        var xiRule = findRule(xhr.__mdmFURL || '', xhr.__mdmFMethod || 'GET', 'intercept');
        if (xiRule) {
          var xapplied = applyInterceptRule(xiRule, xhr.__mdmFURL || '', xhr.__mdmFMethod || 'GET', xhr.__mdmFReqHeaders || {}, body);
          if (xapplied.blocked) {
            post({kind: 'forensic', type: 'intercept', method: xhr.__mdmFMethod || 'GET', url: String(xhr.__mdmFURL || ''), status: 403, message: 'Rule ' + xiRule.name + ': diblokir', stack: stk});
            try { xhr.dispatchEvent(new Event('error')); } catch (e5) {}
            return;
          }
          if (xapplied.changed.length) {
            post({kind: 'forensic', type: 'intercept', method: xhr.__mdmFMethod || 'GET', url: String(xapplied.url), status: 0, message: 'Rule ' + xiRule.name + ': ' + xapplied.changed.join(', '), stack: stk});
          }
          if (xapplied.url !== (xhr.__mdmFURL || '')) {
            try { origOpen.call(xhr, xhr.__mdmFMethod || 'GET', xapplied.url); xhr.__mdmFURL = xapplied.url; } catch (e6) {}
          }
          if (xapplied.changedHeader) {
            try { origSetHeader.call(xhr, xapplied.changedHeader.name, xapplied.changedHeader.value); xhr.__mdmFReqHeaders = xapplied.headers; } catch (e7) {}
          }
          return origSend.call(xhr, xapplied.body);
        }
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
      window.__mdmForensicsDomSnapshot = domSnapshot;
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
          if (cvs.toDataURL && !cvs.toDataURL.__mdmFHooked) {
            var origToDataURL = cvs.toDataURL;
            cvs.toDataURL = function() { trackApi('canvas.toDataURL'); return origToDataURL.apply(this, arguments); };
            cvs.toDataURL.__mdmFHooked = true;
          }
          if (cvs.toBlob && !cvs.toBlob.__mdmFHooked) {
            var origToBlob = cvs.toBlob;
            cvs.toBlob = function() { trackApi('canvas.toBlob'); return origToBlob.apply(this, arguments); };
            cvs.toBlob.__mdmFHooked = true;
          }
          var ctx2d = CanvasRenderingContext2D.prototype;
          if (ctx2d && ctx2d.getImageData && !ctx2d.getImageData.__mdmFHooked) {
            var origGetImageData = ctx2d.getImageData;
            ctx2d.getImageData = function() { trackApi('canvas.getImageData'); return origGetImageData.apply(this, arguments); };
            ctx2d.getImageData.__mdmFHooked = true;
          }
          var glProto = null;
          try { var t = document.createElement('canvas').getContext('webgl'); if (t) glProto = Object.getPrototypeOf(t); } catch (e) {}
          if (glProto && glProto.getParameter && !glProto.getParameter.__mdmFHooked) {
            var origGetParameter = glProto.getParameter;
            glProto.getParameter = function(p) {
              try { if (p === 37445 || p === 37446) trackApi('webgl.getParameter(UNMASKED_' + (p === 37445 ? 'VENDOR' : 'RENDERER') + ')'); } catch (e) {}
              return origGetParameter.apply(this, arguments);
            };
            glProto.getParameter.__mdmFHooked = true;
          }
          if (navigator.getBattery && !navigator.getBattery.__mdmFHooked) {
            var origBattery = navigator.getBattery.bind(navigator);
            navigator.getBattery = function() { trackApi('navigator.getBattery'); return origBattery(); };
            navigator.getBattery.__mdmFHooked = true;
          }
          if (document.fonts && document.fonts.check && !document.fonts.check.__mdmFHooked) {
            var origCheck = document.fonts.check.bind(document.fonts);
            document.fonts.check = function() { trackApi('document.fonts.check'); return origCheck.apply(this, arguments); };
            document.fonts.check.__mdmFHooked = true;
          }
          try {
            var acProto = window.AudioContext && window.AudioContext.prototype;
            if (acProto && acProto.createAnalyser && !acProto.createAnalyser.__mdmFHooked) {
              var origAnalyser = acProto.createAnalyser;
              acProto.createAnalyser = function() { trackApi('AudioContext.createAnalyser'); return origAnalyser.apply(this, arguments); };
              acProto.createAnalyser.__mdmFHooked = true;
            }
          } catch (e) {}
        } catch (e) {}
      }
      // ---- sendBeacon + EventSource ----
      function hookBeaconSSE() {
        try {
          if (navigator.sendBeacon && !navigator.sendBeacon.__mdmFHooked) {
            var origBeacon = navigator.sendBeacon.bind(navigator);
            navigator.sendBeacon = function(url, data) {
              if (on()) {
                var text = '';
                try { text = (typeof data === 'string') ? data : (data ? '[binary ' + (data.byteLength || data.size || '?') + ' B]' : ''); } catch (e) { text = ''; }
                post({kind: 'forensic', type: 'request', method: 'BEACON', url: String(url), reqBody: String(text).slice(0, 4000), resBody: '', stack: stackOf()});
              }
              return origBeacon(url, data);
            };
            navigator.sendBeacon.__mdmFHooked = true;
          }
          var OrigES = window.EventSource;
          if (OrigES && !OrigES.__mdmFHooked) {
            OrigES.__mdmFHooked = true;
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
      function hookEvalWasm() {
        try {
          if (window.__mdmFEvalHooked) return;
          window.__mdmFEvalHooked = true;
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
          if (!window.__mdmFEvalHooked) return;
          window.__mdmFEvalHooked = false;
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
          if (window.__mdmFRtcHooked) return;
          window.__mdmFRtcHooked = true;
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
          if (!window.__mdmFRtcHooked) return;
          window.__mdmFRtcHooked = false;
          if (origRTCPeerConnection) window.RTCPeerConnection = origRTCPeerConnection;
        } catch (e) {}
      }
      // ---- IndexedDB inspection (v1.0.99): lazy like eval ----
      var origIDBOpen = null;
      var origIDBAdd = null, origIDBPut = null;
      function hookIndexedDB() {
        try {
          if (window.__mdmFIdbHooked) return;
          window.__mdmFIdbHooked = true;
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
              if (proto.add && !proto.add.__mdmFHooked) { origIDBAdd = proto.add; proto.add = function(v, k) { if (on()) { try { post({kind: 'forensic', type: 'idb', url: location.href, message: 'IDB add ke ' + (this.name || '?') + ' key=' + String(k === undefined ? '' : k) + ' val=' + String(typeof v === 'string' ? v : JSON.stringify(v)).slice(0, 200), stack: ''}); } catch (e) {} } return origIDBAdd.apply(this, arguments); }; proto.add.__mdmFHooked = true; }
              if (proto.put && !proto.put.__mdmFHooked) { origIDBPut = proto.put; proto.put = function(v, k) { if (on()) { try { post({kind: 'forensic', type: 'idb', url: location.href, message: 'IDB put ke ' + (this.name || '?') + ' key=' + String(k === undefined ? '' : k) + ' val=' + String(typeof v === 'string' ? v : JSON.stringify(v)).slice(0, 200), stack: ''}); } catch (e) {} } return origIDBPut.apply(this, arguments); }; proto.put.__mdmFHooked = true; }
            }
          } catch (e3) {}
        } catch (e) {}
      }
      function unhookIndexedDB() {
        try {
          if (!window.__mdmFIdbHooked) return;
          window.__mdmFIdbHooked = false;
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
      window.__mdmForensicsSwSnapshot = swCacheSnapshot;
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
      window.__mdmForensicsPerfSnapshot = perfSnapshot;
      window.__mdmForensicsHookEval = hookEvalWasm;
      window.__mdmForensicsUnhookEval = unhookEvalWasm;
      window.__mdmForensicsHookRTC = hookWebRTC;
      window.__mdmForensicsUnhookRTC = unhookWebRTC;
      window.__mdmForensicsHookIDB = hookIndexedDB;
      window.__mdmForensicsUnhookIDB = unhookIndexedDB;
      hookDom();
      hookTracking();
      hookBeaconSSE();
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
        var event = ForensicEvent(
            kind: type == "hmac" ? .hmac : type == "key" ? .key : type == "hash" ? .hash : type == "ws" ? .ws : type == "dom" ? .dom : type == "track" ? .track : type == "sse" ? .sse : type == "eval" ? .eval : type == "wasm" ? .wasm : type == "webrtc" ? .webrtc : type == "sw" ? .sw : type == "idb" ? .idb : type == "perf" ? .perf : type == "intercept" || type == "breakpoint" ? .intercept : .request,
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
            redirected: body["redirected"] as? Bool ?? false)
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
        }
        let host = URL(string: event.url)?.host ?? "web"
        var bucket = forensicEvents[host] ?? []
        if bucket.count >= Self.forensicEventCap { bucket.removeFirst(bucket.count - Self.forensicEventCap + 1) }
        bucket.append(event)
        forensicEvents[host] = bucket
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
        fetchStorageDump { [weak self] cookies, local, session in
            DispatchQueue.main.async { self?.forensicStorageBefore = (cookies, local, session) }
        }
        evaluateJS(WebForensics.recordFlagOn, completion: nil)
        applyInterceptRules()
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
        applyInterceptRules()
    }

    // MARK: - v1.0.98: intercept & breakpoint rules

    static var interceptRulesFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("mdm-intercept-rules.json")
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
    func applyInterceptRules() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(interceptRules),
              let json = String(data: data, encoding: .utf8) else { return }
        let script = "window.__mdmInterceptRules = " + json + "; window.__mdmInterceptOn = " + (interceptEnabled ? "true" : "false") + ";"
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
        evaluateJS("if (window.__mdmBreakpointResolve) window.__mdmBreakpointResolve.apply(null, " + json + ");", completion: nil)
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

    // MARK: - v1.0.97: baseline diff + laporan HTML

    static func forensicBaselineURL(host: String) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("mdm-forensic-baseline-" + host.replacingOccurrences(of: ".", with: "-") + ".json")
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
            }
            return "<span style=\"display:inline-block;background:" + color + ";color:#fff;border-radius:10px;padding:2px 8px;font-size:11px;font-weight:600\">" + esc(label) + "</span>"
        }
        var html = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Laporan Forensik — " + esc(host) + "</title>"
        html += "<style>body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;margin:24px;max-width:960px;color:#1f2937;line-height:1.5}h1{font-size:22px;margin-bottom:4px}h2{font-size:17px;margin:28px 0 8px;border-bottom:2px solid #e5e7eb;padding-bottom:4px}.sub{color:#6b7280;font-size:13px}.cards{display:flex;flex-wrap:wrap;gap:10px;margin:16px 0}.card{border:1px solid #e5e7eb;border-radius:10px;padding:10px 14px;min-width:110px}.card b{font-size:20px;display:block}.card span{font-size:12px;color:#6b7280}table{border-collapse:collapse;width:100%;font-size:13px}th,td{border:1px solid #e5e7eb;padding:6px 8px;text-align:left;vertical-align:top}th{background:#f9fafb}code{font-size:12px;word-break:break-all;background:#f3f4f6;border-radius:4px;padding:1px 4px}details{margin-top:6px}summary{cursor:pointer;color:#2563eb;font-size:12px}.finding{border-left:3px solid #d97706;background:#fffbeb;border-radius:0 8px 8px 0;padding:8px 12px;margin:8px 0;font-size:13px}.finding.tok{border-color:#dc2626;background:#fef2f2}.finding.ok{border-color:#16a34a;background:#f0fdf4}ul{font-size:13px}</style></head><body>"
        html += "<h1>Laporan Forensik — " + esc(host) + "</h1><p class=\"sub\">Direkam " + stamp + " · Mister Download Manager · buka file ini di browser apa pun, tanpa internet.</p>"
        let tokenFindings = events.flatMap { $0.tokens }
        let hmacEvents = events.filter { $0.kind == .hmac }
        let keyEvents = events.filter { $0.kind == .key }
        let m3u8Events = events.filter { $0.m3u8 != nil }
        let trackEvents = events.filter { $0.kind == .track }
        let reqCount = events.filter { $0.kind == .request }.count
        let setCookies = events.flatMap { e in e.resHeaders.filter { $0.key.lowercased() == "set-cookie" }.map { $0.value } }
        html += "<div class=\"cards\">"
        html += "<div class=\"card\"><b>" + String(events.count) + "</b><span>total event</span></div>"
        html += "<div class=\"card\"><b>" + String(reqCount) + "</b><span>request</span></div>"
        html += "<div class=\"card\"><b>" + String(tokenFindings.count) + "</b><span>token ditemukan</span></div>"
        html += "<div class=\"card\"><b>" + String(hmacEvents.count) + "</b><span>HMAC</span></div>"
        html += "<div class=\"card\"><b>" + String(m3u8Events.count) + "</b><span>playlist m3u8</span></div>"
        html += "<div class=\"card\"><b>" + String(trackEvents.count) + "</b><span>API pelacak</span></div>"
        html += "</div>"
        // --- Temuan penting dulu: jawaban atas pertanyaan "token dibuat gimana, siapa yang manggil, HMAC dari mana" ---
        html += "<h2>Temuan penting</h2>"
        if tokenFindings.isEmpty && hmacEvents.isEmpty && m3u8Events.isEmpty && trackEvents.isEmpty {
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
            case .request: kindName = e.method.isEmpty ? "Request" : e.method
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
            }
            var oneLine = esc(e.url)
            if e.kind == .hmac { oneLine = esc(e.algo + " " + e.hash + " — " + String(e.message.prefix(120))) }
            if e.kind == .track || e.kind == .dom { oneLine = esc(String(e.message.prefix(160))) }
            if e.kind == .ws || e.kind == .sse { oneLine = esc(String(e.message.prefix(160))) }
            if e.kind == .eval || e.kind == .wasm || e.kind == .intercept { oneLine = esc(String(e.message.prefix(160))) }
            if e.kind == .webrtc || e.kind == .sw || e.kind == .idb { oneLine = esc(String(e.message.prefix(160))) }
            if e.kind == .perf { oneLine = esc("Waterfall · " + String(e.perf?.resources.count ?? 0) + " resource") }
            if e.kind == .key { oneLine = esc(String(e.keyInfo.prefix(160))) }
            if e.kind == .hash { oneLine = esc(String(e.hex.prefix(80))) }
            var more = ""
            if !e.tokens.isEmpty {
                more += "<b>Token:</b><br>"
                for t in e.tokens { more += esc(t.kind + " · " + t.location + " · " + t.name + ": " + t.value) + "<br>" }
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
            let detailCell = oneLine + (more.isEmpty ? "" : "<details><summary>Lihat detail</summary>" + more + "</details>")
            html += "<tr><td>" + tf.string(from: e.time) + "</td><td>" + badge(e.kind, kindName) + "</td><td>" + detailCell + "</td><td>" + (e.status > 0 ? String(e.status) : "—") + "</td></tr>"
        }
        html += "</table><p class=\"sub\">Dibuat oleh Mister Download Manager · Rekam Forensik v1.0.97</p></body></html>"
        let name = "Forensik-" + host.replacingOccurrences(of: ".", with: "-") + "-" + stamp + ".html"
        let url = DownloadStore.downloadsDirectory().appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: DownloadStore.downloadsDirectory(), withIntermediateDirectories: true)
            try Data(html.utf8).write(to: url)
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
    @State private var waterfallEvent: ForensicEvent?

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

    private var filters: [String] { ["Semua", "Request", "Token", "HMAC", "Media", "WebSocket", "EventSource", "DOM", "Pelacak", "Cookie", "Kunci", "Eval", "WASM", "Intercept", "WebRTC", "SW/Cache", "IndexedDB", "Waterfall"] }

    private var endpoints: [ApiEndpoint] {
        EndpointExtractor.extract(from: hostEvents, pageHost: activeHost)
    }

    private var filtered: [ForensicEvent] {
        var list: [ForensicEvent]
        switch filter {
        case "Request": list = hostEvents.filter { $0.kind == .request }
        case "Token": list = hostEvents.filter { !$0.tokens.isEmpty }
        case "HMAC": list = hostEvents.filter { $0.kind == .hmac }
        case "Media": list = hostEvents.filter { $0.isMedia || $0.m3u8 != nil }
        case "WebSocket": list = hostEvents.filter { $0.kind == .ws }
        case "EventSource": list = hostEvents.filter { $0.kind == .sse }
        case "DOM": list = hostEvents.filter { $0.kind == .dom }
        case "Pelacak": list = hostEvents.filter { $0.kind == .track }
        case "Cookie": list = hostEvents.filter { e in
            e.kind == .request && (e.resHeaders.keys.contains { $0.lowercased() == "set-cookie" } || e.reqHeaders.keys.contains { $0.lowercased() == "cookie" })
        }
        case "Kunci": list = hostEvents.filter { $0.kind == .key || $0.kind == .hash }
        case "Eval": list = hostEvents.filter { $0.kind == .eval }
        case "WASM": list = hostEvents.filter { $0.kind == .wasm }
        case "Intercept": list = hostEvents.filter { $0.kind == .intercept }
        case "WebRTC": list = hostEvents.filter { $0.kind == .webrtc }
        case "SW/Cache": list = hostEvents.filter { $0.kind == .sw }
        case "IndexedDB": list = hostEvents.filter { $0.kind == .idb }
        case "Waterfall": list = hostEvents.filter { $0.kind == .perf }
        default: list = hostEvents
        }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return list }
        return list.filter { e in
            e.url.lowercased().contains(q) || e.method.lowercased().contains(q) || e.message.lowercased().contains(q)
            || e.hex.lowercased().contains(q) || e.keyInfo.lowercased().contains(q) || e.stack.lowercased().contains(q)
            || e.reqBody.lowercased().contains(q) || e.resBody.lowercased().contains(q)
            || e.tokens.contains { $0.value.lowercased().contains(q) || $0.name.lowercased().contains(q) }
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
                        Label(hostEvents.isEmpty ? "Belum merekam" : "Rekaman berhenti", systemImage: "record.circle")
                            .foregroundStyle(.secondary)
                    }
                    Text("\(hostEvents.count) event")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(session.forensicRecording ? "Berhenti" : "Mulai Rekam") {
                        if session.forensicRecording { session.stopForensicRecording() } else { session.startForensicRecording() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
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
                        Text("1. Halaman web jalan di browser MDM. Skrip perekam yang dipasang di awal dokumen menangkap fetch/XHR, WebSocket, EventSource, crypto (HMAC/kunci), DOM, dan API pelacak.").font(.caption2)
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
                        Text("Semua request, token, HMAC, dan playlist m3u8 dari website ini akan dicatat di sini — terpisah dari website lain.")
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
                        }
                        Section("Timeline") {
                            ForEach(filtered) { event in
                                DisclosureGroup(isExpanded: Binding(
                                    get: { expanded.contains(event.id) },
                                    set: { isOn in if isOn { expanded.insert(event.id) } else { expanded.remove(event.id) } }
                                )) {
                                    ForensicDetailView(event: event, hostEvents: hostEvents, onReplay: { replayEvent = event })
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
            .sheet(isPresented: $showDiff) {
                if let d = diff { ForensicDiffView(diff: d) }
            }
            .sheet(item: $replayEvent) { event in
                ReplayView(event: event)
            }
            .sheet(isPresented: $showingIntercept) {
                InterceptRulesView(session: session)
            }
            .sheet(isPresented: $showingCallGraph) {
                CallGraphView(events: hostEvents)
            }
            .sheet(isPresented: $showingSecrets) {
                SecretScanView(findings: secretFindings)
            }
            .sheet(isPresented: $showingTrackerMap) {
                TrackerMapView(hostEvents: hostEvents, pageHost: activeHost)
            }
            .sheet(isPresented: $showingFingerprint) {
                FingerprintView(hostEvents: hostEvents)
            }
            .sheet(isPresented: $showingDomDiff) {
                DomDiffView(hostEvents: hostEvents)
            }
            .sheet(isPresented: $showingSinkScan) {
                SinkScanView(findings: sinkFindings)
            }
            .sheet(item: $waterfallEvent) { event in
                if let p = event.perf { WaterfallView(snapshot: p) }
            }
            .sheet(item: $session.pendingBreakpoint) { event in
                BreakpointSheet(event: event, session: session)
            }
            .onAppear { session.loadInterceptRules() }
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
    var hostEvents: [ForensicEvent] = []
    var onReplay: (() -> Void)? = nil
    @State private var mediaSaving = false
    @State private var mediaSaved: String?
    @State private var gqlLoading = false
    @State private var gqlTypes: [String]?
    @State private var mapLoading = false
    @State private var mapSources: [String]?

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
                            TokenRecipeView(token: t, hostEvents: hostEvents)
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
            if event.kind == .dom {
                DetailSection(title: "Struktur halaman") {
                    Text(event.message).font(.caption2).textSelection(.enabled)
                }
            }
            if event.kind == .track {
                DetailSection(title: "API pelacakan") {
                    Text(event.message).font(.caption2).textSelection(.enabled)
                    Text("Halaman ini memanggil API yang biasa dipakai untuk fingerprinting. Lihat \"Siapa yang memanggil\" di atas untuk skrip pemanggilnya.").font(.caption2).foregroundStyle(.secondary)
                }
            }
            if event.kind == .sse {
                DetailSection(title: "Pesan Server-Sent Event (diterima)") {
                    Text(event.url).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                    if !event.message.isEmpty { Text(event.message).font(.caption2).textSelection(.enabled) }
                    Button("Salin pesan") { UIPasteboard.general.string = event.message }
                }
            }
            if event.kind == .eval {
                DetailSection(title: "Kode yang dieksekusi (eval)") {
                    Text(event.message).font(.caption2).textSelection(.enabled)
                    Text("eval() / new Function() / setTimeout(string) menjalankan kode sebagai string — tempat umum kode disembunyikan. Lihat \"Siapa yang memanggil\" di atas untuk skrip pemanggilnya.").font(.caption2).foregroundStyle(.secondary)
                    if !event.message.isEmpty { DecodeSection(text: event.message) }
                }
            }
            if event.kind == .wasm {
                DetailSection(title: "WebAssembly") {
                    Text(event.message).font(.caption2).textSelection(.enabled)
                    Text("Halaman ini memuat/mengompilasi modul WebAssembly. Kunci atau logika yang dikompilasi ke WASM tidak bisa dibaca dari sini — yang tercatat hanya kapan dan oleh siapa modul itu dimuat, plus daftar ekspor/impornya bila tertangkap.").font(.caption2).foregroundStyle(.secondary)
                }
            }
            if event.kind == .intercept {
                DetailSection(title: "Intercept / Breakpoint") {
                    Text(event.message).font(.caption2).textSelection(.enabled)
                    Text(event.method + " " + event.url).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                    if !event.bpId.isEmpty { Text("Request ini sempat ditahan breakpoint — dilepas atau dibatalkan dari sheet breakpoint.").font(.caption2).foregroundStyle(.secondary) }
                }
            }
            if event.kind == .webrtc {
                DetailSection(title: "WebRTC") {
                    Text(event.message).font(.caption2).textSelection(.enabled)
                    Text("Koneksi realtime halaman ini — ICE candidate, SDP, dan data channel yang lewat.").font(.caption2).foregroundStyle(.secondary)
                }
            }
            if event.kind == .sw {
                DetailSection(title: "Service Worker / Cache") {
                    Text(event.message).font(.caption2).textSelection(.enabled)
                }
            }
            if event.kind == .idb {
                DetailSection(title: "IndexedDB") {
                    Text(event.message).font(.caption2).textSelection(.enabled)
                }
            }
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
            if let m = event.m3u8 {
                DetailSection(title: "Playlist m3u8") {
                    Text(m.isMaster ? "Master playlist · \(m.variants) varian kualitas" : "Media playlist · \(m.segments) segmen").font(.caption2)
                    ForEach(m.tokenParams, id: \.self) { p in Text("token di URL: " + p).font(.caption2).textSelection(.enabled) }
                }
            }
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
                Button("Salin sebagai cURL") { UIPasteboard.general.string = CurlBuilder.command(for: event) }
                if !event.reqBody.isEmpty {
                    DetailSection(title: "Request body") { Text(event.reqBody).font(.caption2).textSelection(.enabled) }
                    DecodeSection(text: event.reqBody)
                }
                if event.status > 0 {
                    DetailSection(title: "Response (\(event.status), \(event.durationMs) ms)") {
                        if !event.resBody.isEmpty { Text(String(event.resBody.prefix(2000))).font(.caption2).textSelection(.enabled) }
                    }
                    if !event.resBody.isEmpty { DecodeSection(text: event.resBody) }
                }
                Text(event.url).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .padding(.vertical, 4)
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
            do {
                let (data, resp) = try await URLSession.shared.data(for: request)
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let text = String(data: data, encoding: .utf8) ?? "[bukan teks, \(data.count) byte]"
                await MainActor.run {
                    response = "HTTP \(status) · \(ms) ms · \(data.count) byte\n\n" + String(text.prefix(4000))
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
private struct ForensicDiffView: View {
    var diff: ForensicDiff
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if diff.isEmpty {
                    Text("Tidak ada perbedaan dengan baseline — endpoint, token, cookie, dan HMAC yang sama.")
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

// MARK: - v1.0.98: Secret scanner UI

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
    @Environment(\.dismiss) private var dismiss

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
