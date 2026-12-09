import Foundation

/// Automatic in-page media detection for the browser: the page itself
/// (Instagram, Facebook, X, TikTok, any site) is scanned for the
/// <video>/<img> elements and network-loaded media it actually
/// rendered, including blob: video sources that a plain HTML fetch
/// can never see. DRM/encrypted streams are not touched — they
/// simply never appear as downloadable URLs here.
enum MediaDetector {

    /// Scans the live DOM + the resource timing buffer and returns a
    /// JSON array of {kind, url, label, thumb}. Synchronous on
    /// purpose: it must return instantly, like the v0.6.132 scan
    /// that worked on Facebook. The slow fetch/XHR deep scan lives
    /// in deepScanScript and only ever ADDS results afterwards.
    /// Written without regex literals or backslashes so it survives
    /// the Swift string literal.
    static let scanScript = """
    (function() {
      var out = [];
      var seen = {};
      function push(kind, url, label, thumb) {
        if (!url || seen[url]) return;
        if (url.indexOf('data:') === 0) return;
        seen[url] = true;
        out.push({kind: kind, url: url, label: label || '', thumb: thumb || ''});
      }
      function extOf(u) {
        var c = u.split('?')[0].split('#')[0];
        var i = c.lastIndexOf('.');
        return i < 0 ? '' : c.slice(i + 1).toLowerCase();
      }
      var hasBlobVideo = false;
      var videos = document.querySelectorAll('video');
      for (var i = 0; i < videos.length; i++) {
        var v = videos[i];
        var src = v.currentSrc || v.getAttribute('src') || '';
        if (src.indexOf('blob:') === 0) hasBlobVideo = true;
        if (!src && v.srcObject) hasBlobVideo = true;
        var poster = v.getAttribute('poster') || '';
        if (src) push('video', src, v.getAttribute('aria-label') || 'Video', poster);
        var ss = v.querySelectorAll('source');
        for (var j = 0; j < ss.length; j++) {
          var s = ss[j].getAttribute('src');
          if (s) push('video', s, 'Video', poster);
        }
      }
      // YouTube: read the player response the page itself bootstrapped
      // (window.ytInitialPlayerResponse). Formats with a plain url are
      // directly downloadable; entries carrying only signatureCipher
      // need YouTube's deciphering (yt-dlp territory) and are honestly
      // skipped — they never appear as fake items. Progressive formats
      // (formats[]) are single files; adaptive video-only formats are
      // paired with the best MP4 audio and muxed by the app, like
      // DASH. Runs early so the rows survive the 50-item cap: a watch
      // page carries dozens of thumbnail images below.
      try {
        var pr = window.ytInitialPlayerResponse;
        var sd = pr && pr.streamingData;
        if (sd) {
          var ytTitle = '';
          try { ytTitle = (pr.videoDetails && pr.videoDetails.title) || ''; } catch (eY0) {}
          var af = sd.adaptiveFormats || [];
          var ytAudios = [];
          for (var ai = 0; ai < af.length; ai++) {
            var afmt = af[ai];
            if (!afmt || !afmt.url) continue;
            var amime = afmt.mimeType || '';
            if (amime.indexOf('audio/') === 0) ytAudios.push(afmt);
          }
          ytAudios.sort(function(a, b) {
            var aMp4 = (a.mimeType || '').indexOf('mp4') >= 0 ? 1 : 0;
            var bMp4 = (b.mimeType || '').indexOf('mp4') >= 0 ? 1 : 0;
            if (aMp4 !== bMp4) return bMp4 - aMp4;
            return (b.bitrate || 0) - (a.bitrate || 0);
          });
          var bestAudio = ytAudios.length ? ytAudios[0].url : '';
          var progByLabel = {};
          var prog = sd.formats || [];
          for (var pi = 0; pi < prog.length; pi++) {
            var pfmt = prog[pi];
            if (!pfmt || !pfmt.url) continue;
            var pmime = pfmt.mimeType || '';
            if (pmime.indexOf('video/') !== 0) continue;
            var plabel = pfmt.qualityLabel || ((pfmt.height || 0) + 'p');
            var pprev = progByLabel[plabel];
            var pscore = (pmime.indexOf('mp4') >= 0 ? 1000000000 : 0) + (pfmt.bitrate || 0);
            if (!pprev || pscore > pprev.score) progByLabel[plabel] = {fmt: pfmt, score: pscore, label: plabel};
          }
          var progList = [];
          for (var pk in progByLabel) progList.push(progByLabel[pk]);
          progList.sort(function(a, b) { return (b.fmt.height || 0) - (a.fmt.height || 0); });
          for (var pqi = 0; pqi < progList.length; pqi++) {
            var pe = progList[pqi];
            out.push({kind: 'youtube', url: pe.fmt.url, label: 'YouTube ' + pe.label, thumb: '', audioUrl: '', title: ytTitle});
          }
          var vidByLabel = {};
          for (var vi = 0; vi < af.length; vi++) {
            var vfmt = af[vi];
            if (!vfmt || !vfmt.url) continue;
            var vmime = vfmt.mimeType || '';
            if (vmime.indexOf('video/') !== 0) continue;
            var vlabel = vfmt.qualityLabel || ((vfmt.height || 0) + 'p');
            var vprev = vidByLabel[vlabel];
            var vscore = (vmime.indexOf('mp4') >= 0 ? 1000000000 : 0) + (vfmt.bitrate || 0);
            if (!vprev || vscore > vprev.score) vidByLabel[vlabel] = {fmt: vfmt, score: vscore, label: vlabel};
          }
          var vidList = [];
          for (var vk in vidByLabel) vidList.push(vidByLabel[vk]);
          vidList.sort(function(a, b) { return (b.fmt.height || 0) - (a.fmt.height || 0); });
          for (var vqi = 0; vqi < vidList.length && vqi < 6; vqi++) {
            var ve = vidList[vqi];
            out.push({kind: 'youtube', url: ve.fmt.url, label: 'YouTube ' + ve.label, thumb: '', audioUrl: bestAudio, title: ytTitle});
          }
        }
      } catch (eY) {}
      var imgs = document.querySelectorAll('img');
      for (var k = 0; k < imgs.length; k++) {
        var im = imgs[k];
        var w = im.naturalWidth || 0;
        if (w > 0 && w < 120) continue;
        var best = im.currentSrc || im.getAttribute('src') || '';
        var set = im.getAttribute('srcset') || '';
        if (set) {
          var parts = set.split(',');
          var bestW = 0;
          for (var m = 0; m < parts.length; m++) {
            var p = parts[m].trim().split(' ');
            if (p.length >= 2) {
              var ww = parseInt(p[1], 10) || 0;
              if (ww > bestW) { bestW = ww; best = p[0]; }
            } else if (p.length === 1 && bestW === 0) { best = p[0]; }
          }
        }
        if (best) push('image', best, im.getAttribute('alt') || 'Gambar', '');
      }
      var metas = document.querySelectorAll('meta[property="og:video"], meta[property="og:video:secure_url"], meta[property="og:image"], meta[name="twitter:player:stream"]');
      for (var q = 0; q < metas.length; q++) {
        var prop = metas[q].getAttribute('property') || metas[q].getAttribute('name') || '';
        var content = metas[q].getAttribute('content') || '';
        if (!content) continue;
        if (prop.indexOf('video') >= 0 || prop.indexOf('player') >= 0) push('video', content, 'Video', '');
        else push('image', content, 'Gambar', '');
      }
      var anchors = document.querySelectorAll('a[href]');
      for (var a = 0; a < anchors.length; a++) {
        var an = anchors[a];
        var href = an.getAttribute('href') || '';
        if (!href) continue;
        var ae = extOf(href);
        var hasDl = an.hasAttribute('download');
        if (ae === 'mp4' || ae === 'webm' || ae === 'mov' || ae === 'm4v' || ae === 'm3u8' || ae === 'mp3' || ae === 'm4a' || ae === 'ogg' || hasDl) {
          var akind = (ae === 'm3u8') ? 'playlist' : ((ae === 'mp3' || ae === 'm4a' || ae === 'ogg') ? 'audio' : 'video');
          push(akind, href, (an.innerText || '').trim() || 'Tautan unduhan', '');
        }
      }
      try {
        var html = document.documentElement ? document.documentElement.innerHTML : '';
        var idx = 0;
        var foundCount = 0;
        while (foundCount < 20) {
          var pos = html.indexOf('fbcdn.net', idx);
          if (pos < 0) break;
          var start = pos;
          while (start > 0) {
            var ch = html.charAt(start - 1);
            if (ch === '"' || ch === "'" || ch === ' ' || ch === '<' || ch === '(' || ch === '=') break;
            start--;
          }
          var end = pos;
          while (end < html.length) {
            var ch2 = html.charAt(end);
            if (ch2 === '"' || ch2 === "'" || ch2 === ' ' || ch2 === '<' || ch2 === ')') break;
            end++;
          }
          var raw = html.slice(start, end);
          idx = end + 1;
          if (raw.indexOf('http') !== 0) continue;
          var cleaned = raw.split('\\\\/').join('/').split('\\\\u0026').join('&');
          var pathPart = cleaned.split('?')[0];
          if (pathPart.slice(-4).toLowerCase() !== '.mp4') continue;
          if (cleaned.indexOf('bytestart') >= 0 || cleaned.indexOf('byteend') >= 0) continue;
          foundCount++;
          push('video', cleaned, 'Video Facebook', '');
        }
      } catch (err2) {}
      try {
        var res = performance.getEntriesByType('resource');
        for (var n = 0; n < res.length; n++) {
          var u = res[n].name || '';
          var e = extOf(u);
          if (e === 'mp4' || e === 'webm' || e === 'mov' || e === 'm4v') push('video', u, 'Video', '');
          else if (e === 'm3u8' || u.indexOf('m3u8') >= 0) push('playlist', u, 'HLS playlist', '');
          else if (e === 'mpd') push('dash', u, 'DASH manifest', '');
          else if (e === 'mp3' || e === 'm4a' || e === 'ogg') push('audio', u, 'Audio', '');
          else if (e === 'jpg' || e === 'jpeg' || e === 'png' || e === 'webp') push('image', u, 'Gambar', '');
        }
      } catch (err) {}
      // Facebook and Instagram (and other MSE players) hide the
      // stream behind a blob: URL or a MediaSource with no src at
      // all: the playable file comes from a DASH manifest (.mpd)
      // fetched by the player. Surface the manifest itself as a
      // detectable item, the way the console fbReelDownloader /
      // igMasterDownloader scripts read it from the performance log
      // (entries matching mpd/dash/manifest). Runs on every scan,
      // not only when a blob: src was seen: MSE-attached videos
      // often expose no src whatsoever.
      try {
        var res2 = performance.getEntriesByType('resource');
        for (var d = 0; d < res2.length; d++) {
          var du = res2[d].name || '';
          var dl = du.toLowerCase();
          var isManifest = dl.indexOf('.mpd') >= 0 ||
            (dl.indexOf('dash') >= 0 && dl.indexOf('.js') < 0 && dl.indexOf('.json') < 0 && dl.indexOf('.css') < 0) ||
            (dl.indexOf('manifest') >= 0 && dl.indexOf('.json') < 0 && dl.indexOf('webmanifest') < 0);
          if (isManifest) push('dash', du, 'DASH manifest', '');
        }
      } catch (err3) {}
      // Instagram embeds its media URLs in page JSON (script tags
      // carrying video_versions / image_versions2, the data the
      // console igMasterDownloader script reads from _sharedData /
      // __additionalData). Scan those scripts, bounded, and pull
      // out direct fbcdn/cdninstagram file URLs. Escaped sequences
      // are unescaped the same way as in the Facebook HTML scan above.
      try {
        var scripts = document.querySelectorAll('script');
        var scanned = 0;
        for (var s = 0; s < scripts.length && scanned < 15; s++) {
          var txt = scripts[s].textContent || '';
          if (!txt) continue;
          if (txt.indexOf('video_versions') < 0 && txt.indexOf('image_versions2') < 0 && txt.indexOf('fbcdn.net') < 0 && txt.indexOf('cdninstagram.com') < 0) continue;
          scanned++;
          var body = txt.slice(0, 400000);
          var pos = 0;
          var extracted = 0;
          while (extracted < 30) {
            var h = body.indexOf('https://', pos);
            if (h < 0) break;
            var end = h;
            while (end < body.length) {
              var c = body.charAt(end);
              if (c === '"' || c === "'" || c === ' ' || c === '<' || c === '\\\\') break;
              end++;
            }
            var rawU = body.slice(h, end);
            pos = end + 1;
            var cleanU = rawU.split('\\\\/').join('/').split('\\\\u0026').join('&');
            var lp = cleanU.split('?')[0].toLowerCase();
            var tail4 = lp.slice(-4);
            var tail5 = lp.slice(-5);
            if (tail4 === '.mp4' || tail4 === '.jpg' || tail4 === '.png' || tail5 === '.jpeg' || tail5 === '.webp') {
              extracted++;
              push(tail4 === '.mp4' ? 'video' : 'image', cleanU, 'Instagram', '');
            }
          }
        }
      } catch (err4) {}
      // Same idea straight from window._sharedData when the page
      // still exposes it (the debugger script's second half): stringify
      // it, bounded, and pull direct media URLs out of it.
      try {
        var sd = '';
        try { sd = JSON.stringify(window._sharedData || ''); } catch (e5) {}
        if (sd) {
          var sdBody = sd.slice(0, 400000);
          var sdPos = 0;
          var sdFound = 0;
          while (sdFound < 30) {
            var sh = sdBody.indexOf('https://', sdPos);
            if (sh < 0) break;
            var send = sh;
            while (send < sdBody.length) {
              var sc = sdBody.charAt(send);
              if (sc === '"' || sc === "'" || sc === ' ' || sc === '<' || sc === '\\\\') break;
              send++;
            }
            var sdRaw = sdBody.slice(sh, send);
            sdPos = send + 1;
            var sdClean = sdRaw.split('\\\\/').join('/').split('\\\\u0026').join('&');
            var sdLp = sdClean.split('?')[0].toLowerCase();
            if (sdLp.slice(-4) === '.mp4' || sdLp.slice(-4) === '.jpg' || sdLp.slice(-5) === '.m3u8') {
              sdFound++;
              push(sdLp.slice(-5) === '.m3u8' ? 'playlist' : (sdLp.slice(-4) === '.mp4' ? 'video' : 'image'), sdClean, 'Instagram', '');
            }
          }
        }
      } catch (err6) {}
      // window.__additionalDataLoaded* objects (the all-in-one
      // script's scanGlobalData second half): stringify each one,
      // bounded, and pull direct media URLs out of it.
      try {
        for (var wk in window) {
          try {
            if (wk.indexOf('additionalDataLoaded') < 0) continue;
            var wv = window[wk];
            if (!wv || typeof wv !== 'object') continue;
            var ws = '';
            try { ws = JSON.stringify(wv); } catch (e7) { continue; }
            var wbody = ws.slice(0, 400000);
            var wpos = 0;
            var wfound = 0;
            while (wfound < 30) {
              var wh = wbody.indexOf('https://', wpos);
              if (wh < 0) break;
              var wend = wh;
              while (wend < wbody.length) {
                var wc = wbody.charAt(wend);
                if (wc === '"' || wc === "'" || wc === ' ' || wc === '<' || wc === '\\\\') break;
                wend++;
              }
              var wraw = wbody.slice(wh, wend);
              wpos = wend + 1;
              var wclean = wraw.split('\\\\/').join('/').split('\\\\u0026').join('&');
              var wlp = wclean.split('?')[0].toLowerCase();
              if (wlp.slice(-4) === '.mp4' || wlp.slice(-4) === '.jpg' || wlp.slice(-5) === '.jpeg' || wlp.slice(-4) === '.png' || wlp.slice(-5) === '.m3u8' || wlp.slice(-4) === '.mpd') {
                wfound++;
                var wkind = wlp.slice(-5) === '.m3u8' ? 'playlist' : (wlp.slice(-4) === '.mpd' ? 'dash' : (wlp.slice(-4) === '.mp4' ? 'video' : 'image'));
                push(wkind, wclean, 'Meta', '');
              }
            }
          } catch (e8) {}
        }
      } catch (err7) {}
      return JSON.stringify(out.slice(0, 50));
    })()
    """

    /// Live sniffer (UltimateBrowser port): hooks the page's fetch/XHR,
    /// scans the DOM and the resource timing buffer every 3 seconds,
    /// and reports media URLs the moment the player fetches them —
    /// including YouTube videoplayback URLs, whose itag/mime travel
    /// with the report so Swift can label them. Written without regex
    /// literals or backslashes so it survives the Swift string
    /// literal. Segment (.ts) URLs are ignored: only whole files and
    /// manifests are useful rows.
    static let liveSnifferScript = """
    (function() {
      var handler = 'mjrLiveMedia';
      var seen = {};
      function cleanPlayback(u) {
        var parts = u.split('?');
        if (parts.length < 2) return u;
        var pairs = parts[1].split('&');
        var keep = [];
        for (var i = 0; i < pairs.length; i++) {
          var k = pairs[i].split('=')[0];
          if (k === 'sq' || k === 'range') continue;
          keep.push(pairs[i]);
        }
        return parts[0] + '?' + keep.join('&');
      }
      function paramsOf(u) {
        var q = u.split('?')[1] || '';
        var out = {};
        var pairs = q.split('&');
        for (var i = 0; i < pairs.length; i++) {
          var kv = pairs[i].split('=');
          if (kv[0]) out[kv[0]] = kv[1] || '';
        }
        return out;
      }
      function pageTitle() {
        var t = document.title || '';
        var suf = t.indexOf(' - YouTube');
        if (suf >= 0) t = t.slice(0, suf);
        return t;
      }
      function post(url, kind, itag, mime) {
        if (!url) return;
        var key = url;
        if (kind === 'videoplayback') key = (itag || '') + '|' + (mime || '');
        if (seen[key]) return;
        seen[key] = true;
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[handler]) {
            window.webkit.messageHandlers[handler].postMessage({url: url, kind: kind, itag: itag || '', mime: mime || '', title: pageTitle()});
          }
        } catch (e) {}
      }
      function isMediaExt(u) {
        var p = u.split('?')[0].split('#')[0].toLowerCase();
        return p.slice(-5) === '.m3u8' || p.slice(-4) === '.mpd' || p.slice(-4) === '.mp4' || p.slice(-4) === '.m4v' || p.slice(-4) === '.mkv' || p.slice(-5) === '.webm' || p.slice(-4) === '.flv' || p.slice(-4) === '.mov' || p.slice(-4) === '.m4a' || p.slice(-4) === '.mp3' || p.slice(-4) === '.ogg';
      }
      function report(u) {
        if (!u || typeof u !== 'string') return;
        if (u.indexOf('googlevideo.com/videoplayback') >= 0) {
          var pr = paramsOf(u);
          var mime = '';
          try { mime = decodeURIComponent(pr.mime || ''); } catch (e2) { mime = pr.mime || ''; }
          post(cleanPlayback(u), 'videoplayback', pr.itag || '', mime);
          return;
        }
        if (isMediaExt(u)) post(u, 'media', '', '');
      }
      try {
        var ofetch = window.fetch;
        if (ofetch) {
          window.fetch = function() {
            try {
              var a0 = arguments[0];
              report(a0 instanceof Request ? a0.url : a0);
            } catch (e3) {}
            return ofetch.apply(this, arguments);
          };
        }
      } catch (e4) {}
      try {
        var oopen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function(method, url) {
          try { report(url); } catch (e5) {}
          return oopen.apply(this, arguments);
        };
      } catch (e6) {}
      function scanDOM() {
        try {
          var els = document.querySelectorAll('video[src],source[src],audio[src]');
          for (var i = 0; i < els.length; i++) report(els[i].src || els[i].getAttribute('src') || '');
        } catch (e7) {}
      }
      function scanPerf() {
        try {
          var res = performance.getEntriesByType('resource');
          for (var i = 0; i < res.length; i++) report(res[i].name || '');
        } catch (e8) {}
      }
      try {
        document.addEventListener('DOMContentLoaded', function() { scanDOM(); scanPerf(); });
      } catch (e9) {}
      try {
        var mo = new MutationObserver(function() { scanDOM(); });
        if (document.documentElement) mo.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['src'] });
      } catch (e10) {}
      setInterval(function() { scanDOM(); scanPerf(); }, 3000);
    })()
    """

    /// Deep scan follow-up (Threads/Instagram/Facebook): media URLs
    /// live inside JSON responses, not in resource names. Re-fetches
    /// the page's own fetch/XHR calls (GET with credentials, exactly
    /// like the all-in-one and debugger console scripts) and pulls
    /// media URLs out of the response text. Runs SEPARATELY from
    /// scanScript and only ever adds results: when the two were one
    /// async script, a slow or failing re-fetch delayed or emptied
    /// the whole scan, which broke Facebook detection that used to
    /// work. Bounded: at most 10 endpoints, static assets skipped,
    /// 8s each, 25s total, responses sliced to 2 MB.
    static let deepScanScript = """
    (async function() {
      var out = [];
      var seen = {};
      function push(kind, url, label, thumb) {
        if (!url || seen[url]) return;
        if (url.indexOf('data:') === 0) return;
        seen[url] = true;
        out.push({kind: kind, url: url, label: label || '', thumb: thumb || ''});
      }
      // YouTube, yt-dlp-style outcome via the page's own player:
      // yt-dlp itself solves YouTube's signature + PO-token JS
      // challenges with a JS engine and a BotGuard solver (its
      // jsc/ and pot/ provider frameworks) — that machinery cannot
      // run in this Swift app. But the page's own player already
      // solved them with the user's session, and the googlevideo
      // URLs it fetched are directly downloadable. Capture those
      // from the resource timing buffer (the console-script trick
      // used for FB/IG manifests, applied to videoplayback).
      // Per-segment params (sq, range) are stripped so one row per
      // stream survives dedupe; only known itags are kept.
      try {
        var ytTitle = '';
        try { var prY = window.ytInitialPlayerResponse; if (prY && prY.videoDetails) ytTitle = prY.videoDetails.title || ''; } catch (eYT0) {}
        if (!ytTitle) { try { ytTitle = document.title || ''; var suf = ytTitle.indexOf(' - YouTube'); if (suf >= 0) ytTitle = ytTitle.slice(0, suf); } catch (eYT1) {} }
        var itagLabel = {'18':'360p','22':'720p','37':'1080p','38':'3072p','133':'240p','134':'360p','135':'480p','136':'720p','137':'1080p','160':'144p','264':'1440p','266':'2160p','298':'720p','299':'1080p','43':'360p','44':'480p','45':'720p','46':'1080p','242':'240p','243':'360p','244':'480p','247':'720p','248':'1080p','271':'1440p','272':'2160p','278':'144p','302':'720p','303':'1080p','308':'1440p','313':'2160p','315':'2160p','330':'144p','331':'240p','332':'360p','333':'480p','334':'720p','335':'1080p','336':'1440p','337':'2160p','394':'144p','395':'240p','396':'360p','397':'480p','398':'720p','399':'720p','400':'1080p','401':'1080p','402':'1440p','403':'1440p','404':'2160p','405':'2160p'};
        var audRank = {'141':0,'140':1,'251':2,'250':3,'172':4,'171':5,'139':6,'249':7,'256':8,'258':9};
        var ytV = [];
        var ytA = [];
        var seenItag = {};
        var resY = performance.getEntriesByType('resource');
        for (var yi = 0; yi < resY.length; yi++) {
          var yu = resY[yi].name || '';
          if (yu.indexOf('googlevideo.com/videoplayback') < 0) continue;
          var qparts = yu.split('?');
          if (qparts.length < 2) continue;
          var pairs = qparts[1].split('&');
          var itagY = '';
          var mimeY = '';
          var cleanParts = [];
          for (var yj = 0; yj < pairs.length; yj++) {
            var kv = pairs[yj].split('=');
            var kk = kv[0];
            if (kk === 'sq' || kk === 'range') continue;
            cleanParts.push(pairs[yj]);
            if (kk === 'itag') itagY = kv[1] || '';
            if (kk === 'mime') { try { mimeY = decodeURIComponent(kv[1] || ''); } catch (eYM) { mimeY = kv[1] || ''; } }
          }
          if (!itagY) continue;
          var isAud = mimeY.indexOf('audio/') === 0;
          var isVid = mimeY.indexOf('video/') === 0;
          if (!isAud && !isVid) continue;
          if (!isAud && !itagLabel[itagY]) continue;
          if (isAud && audRank[itagY] === undefined) continue;
          var cleanUrl = qparts[0] + '?' + cleanParts.join('&');
          var dkey = itagY + '|' + mimeY;
          if (seenItag[dkey]) continue;
          seenItag[dkey] = true;
          seen[cleanUrl] = true;
          if (isAud) ytA.push({itag: itagY, url: cleanUrl, rank: audRank[itagY]});
          else ytV.push({itag: itagY, label: itagLabel[itagY], mime: mimeY, url: cleanUrl, h: parseInt(itagLabel[itagY], 10) || 0});
        }
        ytA.sort(function(a, b) { return a.rank - b.rank; });
        var bestAud = ytA.length ? ytA[0].url : '';
        ytV.sort(function(a, b) {
          if (b.h !== a.h) return b.h - a.h;
          var aMp4 = a.mime.indexOf('mp4') >= 0 ? 1 : 0;
          var bMp4 = b.mime.indexOf('mp4') >= 0 ? 1 : 0;
          return bMp4 - aMp4;
        });
        for (var yv = 0; yv < ytV.length && yv < 6; yv++) {
          var ve = ytV[yv];
          out.push({kind: 'youtube', url: ve.url, label: 'YouTube ' + ve.label, thumb: '', audioUrl: bestAud, title: ytTitle});
        }
      } catch (eYT) {}
      try {
        var deadline = Date.now() + 25000;
        var entries = performance.getEntriesByType('resource');
        var gql = [];
        for (var g = 0; g < entries.length && gql.length < 10; g++) {
          var en = entries[g];
          if (en.initiatorType !== 'fetch' && en.initiatorType !== 'xmlhttprequest') continue;
          var nm = (en.name || '').toLowerCase().split('?')[0];
          if (nm.slice(-3) === '.js' || nm.slice(-4) === '.css' || nm.slice(-4) === '.png' || nm.slice(-4) === '.jpg' || nm.slice(-5) === '.jpeg' || nm.slice(-4) === '.gif' || nm.slice(-5) === '.webp' || nm.slice(-4) === '.svg' || nm.slice(-4) === '.mp4' || nm.slice(-4) === '.mp3') continue;
          gql.push(en.name);
        }
        for (var gi = 0; gi < gql.length; gi++) {
          if (Date.now() > deadline) break;
          try {
            var ctrl = new AbortController();
            var to = setTimeout(function() { ctrl.abort(); }, 8000);
            var resp = await fetch(gql[gi], { credentials: 'include', signal: ctrl.signal });
            clearTimeout(to);
            if (!resp.ok) continue;
            var txt = await resp.text();
            var gbody = txt.slice(0, 2000000);
            var gpos = 0;
            var gfound = 0;
            while (gfound < 30) {
              var gh = gbody.indexOf('https://', gpos);
              if (gh < 0) break;
              var gend = gh;
              while (gend < gbody.length) {
                var gc = gbody.charAt(gend);
                if (gc === '"' || gc === "'" || gc === ' ' || gc === '<' || gc === '\\\\') break;
                gend++;
              }
              var graw = gbody.slice(gh, gend);
              gpos = gend + 1;
              var gclean = graw.split('\\\\/').join('/').split('\\\\u0026').join('&');
              var glp = gclean.split('?')[0].toLowerCase();
              if (glp.slice(-4) === '.mp4' || glp.slice(-4) === '.jpg' || glp.slice(-5) === '.jpeg' || glp.slice(-4) === '.png' || glp.slice(-5) === '.m3u8' || glp.slice(-4) === '.mpd') {
                gfound++;
                var gkind = glp.slice(-5) === '.m3u8' ? 'playlist' : (glp.slice(-4) === '.mpd' ? 'dash' : (glp.slice(-4) === '.mp4' ? 'video' : 'image'));
                push(gkind, gclean, '', '');
              }
            }
          } catch (ge) {}
        }
      } catch (gerr) {}
      return JSON.stringify(out.slice(0, 50));
    })()
    """

    /// Parses the scan script's JSON into GrabbedMedia, resolving
    /// relative URLs against the page and dropping anything that is
    /// not a downloadable http(s)/blob: URL.
    static func parse(_ result: Any?, baseURL: URL?) -> [GrabbedMedia] {
        guard let text = result as? String,
              let data = text.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var found: [GrabbedMedia] = []
        var seen = Set<String>()
        for item in raw {
            guard let urlString = item["url"] as? String,
                  let kindRaw = item["kind"] as? String else { continue }
            let resolved: String
            if urlString.hasPrefix("blob:") || urlString.hasPrefix("http") {
                resolved = urlString
            } else if let baseURL, let abs = URL(string: urlString, relativeTo: baseURL)?.absoluteURL.absoluteString {
                resolved = abs
            } else {
                continue
            }
            guard !seen.contains(resolved) else { continue }
            seen.insert(resolved)
            let kind: GrabbedMedia.Kind
            switch kindRaw {
            case "video": kind = .video
            case "playlist": kind = .playlist
            case "audio": kind = .audio
            case "dash": kind = .dash
            case "youtube": kind = .youtube
            default: kind = .image
            }
            let label = (item["label"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let thumb = item["thumb"] as? String
            let audioURL = item["audioUrl"] as? String
            let videoTitle = item["title"] as? String
            found.append(GrabbedMedia(url: resolved, kind: kind,
                                      label: label.isEmpty ? defaultLabel(for: kind) : String(label.prefix(80)),
                                      thumbURL: thumb?.isEmpty == false ? thumb : nil,
                                      audioURL: audioURL?.isEmpty == false ? audioURL : nil,
                                      videoTitle: videoTitle?.isEmpty == false ? videoTitle : nil))
        }
        return found
    }

    private static func defaultLabel(for kind: GrabbedMedia.Kind) -> String {
        switch kind {
        case .video: return "Video"
        case .playlist: return "HLS playlist"
        case .audio: return "Audio"
        case .image: return "Gambar"
        case .dash: return "DASH manifest"
        case .youtube: return "Video YouTube"
        }
    }

    /// YouTube itag tables, shared by the live sniffer's Swift side
    /// (the deep-scan JS carries its own copy of the labels). Video
    /// labels mirror yt-dlp's itag map; audio ranks prefer m4a, then
    /// Opus, then the rest.
    enum YouTubeFormat {
        static let videoLabels: [String: String] = [
            "18": "360p", "22": "720p", "37": "1080p", "38": "3072p",
            "133": "240p", "134": "360p", "135": "480p", "136": "720p", "137": "1080p",
            "160": "144p", "264": "1440p", "266": "2160p", "298": "720p", "299": "1080p",
            "43": "360p", "44": "480p", "45": "720p", "46": "1080p",
            "242": "240p", "243": "360p", "244": "480p", "247": "720p", "248": "1080p",
            "271": "1440p", "272": "2160p", "278": "144p",
            "302": "720p", "303": "1080p", "308": "1440p", "313": "2160p", "315": "2160p",
            "330": "144p", "331": "240p", "332": "360p", "333": "480p", "334": "720p",
            "335": "1080p", "336": "1440p", "337": "2160p",
            "394": "144p", "395": "240p", "396": "360p", "397": "480p", "398": "720p",
            "399": "720p", "400": "1080p", "401": "1080p", "402": "1440p", "403": "1440p",
            "404": "2160p", "405": "2160p",
        ]
        static let audioRanks: [String: Int] = [
            "141": 0, "140": 1, "251": 2, "250": 3, "172": 4,
            "171": 5, "139": 6, "249": 7, "256": 8, "258": 9,
        ]

        static func videoLabel(itag: String, mime: String) -> String? {
            guard mime.hasPrefix("video/") else { return nil }
            return videoLabels[itag]
        }
    }

    /// One DASH Representation from a manifest: a direct (usually
    /// signed) media URL plus its type. Video and audio arrive as
    /// separate Representations on Facebook DASH — there is no muxed
    /// single file to offer, so the sheet queues both.
    struct DashRepresentation {
        var url: String
        var mimeType: String
        var codecs: String
        var bandwidth: Int
        var width: Int
        var height: Int
        var contentType: String
        var isVideo: Bool { contentType == "video" || mimeType.hasPrefix("video") }
        var isAudio: Bool { contentType == "audio" || mimeType.hasPrefix("audio") }
    }

    /// Fetches a DASH manifest INSIDE the page (so the page's own
    /// cookies/credentials travel with the request, like the console
    /// script's fetch with credentials:include) and parses its
    /// Representations' BaseURL entries. Async fetch + delivery
    /// through the mjrDashManifest message handler (audit M7):
    /// the old synchronous XHR froze the tab's main thread for up
    /// to 15s on a slow manifest. Same 15s timeout, enforced with
    /// AbortController in-page and a native timeout task.
    static func dashManifestScript(url: String, id: String) -> String {
        let safeURL = url.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        let safeID = id.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        return """
        (function() {
          var url = '\(safeURL)';
          var id = '\(safeID)';
          function post(result) {
            try { window.webkit.messageHandlers.mjrDashManifest.postMessage({id: id, result: result}); } catch (e) {}
          }
          function parse(text) {
            var xml = new DOMParser().parseFromString(text, 'application/xml');
            var reps = xml.getElementsByTagName('Representation');
            var out = [];
            for (var i = 0; i < reps.length; i++) {
              var rep = reps[i];
              var parent = rep.parentNode;
              var base = rep.getElementsByTagName('BaseURL');
              var u = base.length ? (base[0].textContent || '').trim() : '';
              if (!u) continue;
              try { u = new URL(u, url).href; } catch (e) {}
              var mime = rep.getAttribute('mimeType') || (parent && parent.getAttribute('mimeType')) || '';
              var ctype = (parent && parent.getAttribute('contentType')) || '';
              if (!ctype) ctype = mime.indexOf('video') === 0 ? 'video' : (mime.indexOf('audio') === 0 ? 'audio' : '');
              out.push({url: u, mimeType: mime, codecs: rep.getAttribute('codecs') || (parent && parent.getAttribute('codecs')) || '', bandwidth: parseInt(rep.getAttribute('bandwidth') || '0', 10) || 0, width: parseInt(rep.getAttribute('width') || '0', 10) || 0, height: parseInt(rep.getAttribute('height') || '0', 10) || 0, contentType: ctype});
            }
            return JSON.stringify(out);
          }
          var ctrl = null;
          try {
            ctrl = new AbortController();
            setTimeout(function() { try { ctrl.abort(); } catch (e) {} }, 15000);
          } catch (e) {}
          fetch(url, {credentials: 'include', signal: ctrl ? ctrl.signal : undefined})
            .then(function(res) { if (!res.ok) throw new Error('HTTP ' + res.status); return res.text(); })
            .then(function(text) { post(parse(text)); })
            .catch(function(e) { post(JSON.stringify({error: String((e && e.message) || e)})); });
        })()
        """
    }

    static func parseManifest(_ result: Any?) -> [DashRepresentation] {
        guard let text = result as? String,
              let data = text.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return raw.compactMap { item in
            guard let url = item["url"] as? String, url.hasPrefix("http") else { return nil }
            return DashRepresentation(url: url, mimeType: item["mimeType"] as? String ?? "", codecs: item["codecs"] as? String ?? "", bandwidth: item["bandwidth"] as? Int ?? 0, width: item["width"] as? Int ?? 0, height: item["height"] as? Int ?? 0, contentType: item["contentType"] as? String ?? "")
        }
    }

    /// Fetches a blob: URL inside the page and streams it back as
    /// base64 chunks through the mjrMediaBlob message handler. The
    /// URL is escaped for a single-quoted JS string at runtime.
    /// 200 MB cap: a bigger blob aborts instead of exploding memory.
    static func blobFetchScript(url: String, id: String) -> String {
        let safeURL = url.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        let safeID = id.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        return """
        (function() {
          var url = '\(safeURL)';
          var id = '\(safeID)';
          function post(o) { try { window.webkit.messageHandlers.mjrMediaBlob.postMessage(o); } catch (e) {} }
          fetch(url).then(function(r) {
            if (!r.ok) { post({id: id, error: 'HTTP ' + r.status}); return; }
            return r.arrayBuffer().then(function(buf) {
              if (buf.byteLength > 200 * 1024 * 1024) { post({id: id, error: 'too_large'}); return; }
              var bytes = new Uint8Array(buf);
              var CH = 524288;
              var chunks = Math.ceil(bytes.length / CH);
              for (var i = 0; i < chunks; i++) {
                var slice = bytes.subarray(i * CH, Math.min(bytes.length, (i + 1) * CH));
                var bin = '';
                for (var j = 0; j < slice.length; j += 8192) {
                  bin += String.fromCharCode.apply(null, slice.subarray(j, Math.min(slice.length, j + 8192)));
                }
                post({id: id, index: i, total: chunks, chunk: btoa(bin)});
              }
              post({id: id, done: true, total: chunks});
            });
          }).catch(function(e) { post({id: id, error: String((e && e.message) || e)}); });
          return 'mjr-blob-fetch-started';
        })()
        """
    }
}
