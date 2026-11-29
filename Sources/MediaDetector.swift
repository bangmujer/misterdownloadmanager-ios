import Foundation

/// Automatic in-page media detection for the browser: the page itself
/// (Instagram, Facebook, X, TikTok, any site) is scanned for the
/// <video>/<img> elements and network-loaded media it actually
/// rendered, including blob: video sources that a plain HTML fetch
/// can never see. DRM/encrypted streams are not touched — they
/// simply never appear as downloadable URLs here.
enum MediaDetector {

    /// Scans the live DOM + the resource timing buffer and returns a
    /// JSON array of {kind, url, label, thumb}. Written without regex
    /// literals or backslashes so it survives the Swift string literal.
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
      var videos = document.querySelectorAll('video');
      for (var i = 0; i < videos.length; i++) {
        var v = videos[i];
        var src = v.currentSrc || v.getAttribute('src') || '';
        var poster = v.getAttribute('poster') || '';
        if (src) push('video', src, v.getAttribute('aria-label') || 'Video', poster);
        var ss = v.querySelectorAll('source');
        for (var j = 0; j < ss.length; j++) {
          var s = ss[j].getAttribute('src');
          if (s) push('video', s, 'Video', poster);
        }
      }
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
          else if (e === 'm3u8') push('playlist', u, 'HLS playlist', '');
          else if (e === 'mp3' || e === 'm4a' || e === 'ogg') push('audio', u, 'Audio', '');
          else if (e === 'jpg' || e === 'jpeg' || e === 'png' || e === 'webp') push('image', u, 'Gambar', '');
        }
      } catch (err) {}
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
            default: kind = .image
            }
            let label = (item["label"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let thumb = item["thumb"] as? String
            found.append(GrabbedMedia(url: resolved, kind: kind,
                                      label: label.isEmpty ? defaultLabel(for: kind) : String(label.prefix(80)),
                                      thumbURL: thumb?.isEmpty == false ? thumb : nil))
        }
        return found
    }

    private static func defaultLabel(for kind: GrabbedMedia.Kind) -> String {
        switch kind {
        case .video: return "Video"
        case .playlist: return "HLS playlist"
        case .audio: return "Audio"
        case .image: return "Gambar"
        }
    }

    /// Fetches a blob: URL inside the page and streams it back as
    /// base64 chunks through the mdmMediaBlob message handler. The
    /// URL is escaped for a single-quoted JS string at runtime.
    /// 200 MB cap: a bigger blob aborts instead of exploding memory.
    static func blobFetchScript(url: String, id: String) -> String {
        let safeURL = url.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        let safeID = id.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        return """
        (function() {
          var url = '\(safeURL)';
          var id = '\(safeID)';
          function post(o) { try { window.webkit.messageHandlers.mdmMediaBlob.postMessage(o); } catch (e) {} }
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
          return 'mdm-blob-fetch-started';
        })()
        """
    }
}
