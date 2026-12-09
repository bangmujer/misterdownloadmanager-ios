import CefSwiftUI
import Foundation

// Hook forensik untuk app Mac native: SALINAN VERBATIM hook iOS
// (WebForensics.hookScript, Sources/Browser/WebForensics.swift) dengan
// DUA perubahan saja:
//   1. Transport: iOS mengirim event lewat
//      `window.webkit.messageHandlers.mjrDevTools.postMessage(msg)`;
//      di CEF tidak ada `window.webkit`, jadi event dikirim lewat
//      CefBridge `mjrForensics` (lihat NativeForensicsStore.bridge):
//      `window.mjrForensics.event(JSON.stringify(msg))`.
//   2. Bootstrap di akhir: tiap dokumen baru menanyakan state rekaman +
//      aturan intercept ke native (`mjrForensics.state`), supaya flag
//      `__mjrForensicsOn` hidup lagi setelah navigasi tanpa perlu
//      delegate load dari Swift.
// Jangan edit JS hook di bawah langsung — sumber kebenaran tetap file
// iOS itu; kalau hook berubah di iOS, salin ulang ke sini (lalu ulangi
// dua perubahan di atas).
enum NativeForensicsHook {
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
          if (window.mjrForensics && window.mjrForensics.event) { window.mjrForensics.event(JSON.stringify(msg)); }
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
    ;(function() {
      try {
        if (window.mjrForensics && window.mjrForensics.state) {
          window.mjrForensics.state('ping').then(function(s) {
            try {
              window.__mjrForensicsOn = !!s.recording;
              window.__mjrInterceptRules = s.rules || [];
              window.__mjrInterceptOn = !!s.interceptOn;
              if (window.__mjrForensicsOn) {
                if (window.__mjrForensicsWatchCryptoJS) window.__mjrForensicsWatchCryptoJS();
                if (window.__mjrForensicsDomSnapshot) window.__mjrForensicsDomSnapshot();
                if (window.__mjrForensicsHookEval) window.__mjrForensicsHookEval();
                if (window.__mjrForensicsHookRTC) window.__mjrForensicsHookRTC();
                if (window.__mjrForensicsHookIDB) window.__mjrForensicsHookIDB();
                if (window.__mjrForensicsSwSnapshot) window.__mjrForensicsSwSnapshot();
                if (window.__mjrForensicsPerfSnapshot) window.__mjrForensicsPerfSnapshot();
              }
            } catch (e) {}
          }).catch(function() {});
        }
      } catch (e) {}
    })();
    """

    /// Script hook sebagai CefUserScript: document-start, main frame saja
    /// (sama seperti WKUserScript di iOS).
    static func forensicsUserScript() -> CefUserScript {
        CefUserScript(source: hookScript, injectionTime: .documentStart, frames: .mainFrame)
    }
}
