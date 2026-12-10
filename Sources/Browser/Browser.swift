import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import NaturalLanguage
import Translation
import ZIPFoundation

// MARK: - Browser, ad-block, tab groups & "Ask AI"
//
// What iOS allows here, and what it does not:
// - YES: an in-app WKWebView browser with tabs, tab groups, private
//   (incognito) tabs, download capture into the MJR Browser queue, video/media
//   finding, and content-rule ad blocking.
// - YES: built-in + custom URL filters running TOGETHER (both lists are
//   compiled into one WKContentRuleList; allowlist rules win).
// - YES: "Ask AI" about the open page via the providers' own APIs
//   (Gemini, ChatGPT, Claude). API keys are entered in the app and kept
//   in the device Keychain — never in the app's settings file.
// - NO: real Chrome extensions. Chrome's extension APIs do not exist on
//   iOS. The "extensions" here are small JavaScript userscripts the user
//   can toggle, edit and add — same mechanism Safari extensions use,
//   without pretending to be Chrome extensions.
// - NO: a built-in Muse API. Meta does not publish a public API for the
//   Meta AI assistant, so the Muse option opens meta.ai in a new tab
//   and copies the question + page context for pasting. It is labelled
//   as a web hand-off, not an in-app answer.
// - The glass look uses system materials (ultraThinMaterial), which render
//   as Safari-style liquid glass on iOS 26 and as frosted glass on
//   iOS 16/17. No iOS 26-only API is used, so the iOS 16 target still
//   builds: no glassEffect, no ContentUnavailableView, no parameter-less
//   onChange, no List(selection:) with a non-optional binding.

struct BrowserExtension: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var source: String
    var enabled: Bool
    var atDocumentStart: Bool = false
    /// @match/@include patterns from the userscript header. Empty means
    /// the script runs on every page (the old behaviour, kept for the
    /// builtins and hand-written extensions).
    var matches: [String] = []
    /// @exclude patterns: pages matching one never run the script.
    var excludes: [String] = []
    /// Built-in extensions shipped with the app (cookie banners,
    /// overlays, Gallery Unlock). Locked in the Extensions sheet:
    /// on/off only — the source cannot be viewed or edited and the
    /// extension cannot be deleted. Defaults to false so settings
    /// saved before the flag existed decode as ordinary user
    /// extensions; the v11 migration marks the pristine copies.
    var builtin: Bool = false

    /// Imported from a real WebExtension (.zip/.crx/folder): the
    /// chrome/browser shim is injected for these, their files live
    /// under importedExtId in the extensions store, and they may
    /// carry converted declarativeNetRequest rules.
    var imported: Bool = false
    var importedExtId: String = ""
    /// Converted declarativeNetRequest rules (WKContentRuleList JSON),
    /// compiled alongside the Ghostery lists while enabled.
    var dnrRulesJSON: String? = nil

    /// The source wrapped so it installs at most once per document:
    /// document-start scripts are registered as user scripts AND
    /// evaluated directly on navigation commit/finish (user scripts
    /// registered that late do not reliably run in the committing
    /// document), and without this guard the prototype hijacks in a
    /// script like Gallery Unlock would install twice.
    var guardedSource: String {
        "(function(){if(window['__mjrExtInstalled_\(id.uuidString)'])return;window['__mjrExtInstalled_\(id.uuidString)']=true;\n" + source + "\n})();"
    }

    /// Tampermonkey-style @match glob: scheme/host/path with `*`
    /// wildcards; `*.host` matches the host and its subdomains.
    static func patternMatches(_ pattern: String, url: URL) -> Bool {
        let p = pattern.trimmingCharacters(in: .whitespaces)
        if p == "<all_urls>" { return true }
        guard let schemeEnd = p.range(of: "://") else { return false }
        let scheme = String(p[..<schemeEnd.lowerBound]).lowercased()
        let rest = String(p[schemeEnd.upperBound...])
        guard let slash = rest.firstIndex(of: "/") else { return false }
        let hostPart = String(rest[..<slash]).lowercased()
        let pathPart = String(rest[slash...])
        if scheme != "*" && scheme != (url.scheme ?? "").lowercased() { return false }
        let host = (url.host ?? "").lowercased()
        if hostPart != "*" {
            if hostPart.hasPrefix("*.") {
                let base = String(hostPart.dropFirst(2))
                if host != base && !host.hasSuffix("." + base) { return false }
            } else if host != hostPart { return false }
        }
        let escaped = NSRegularExpression.escapedPattern(for: pathPart).replacingOccurrences(of: "\\*", with: ".*")
        guard let regex = try? NSRegularExpression(pattern: "^" + escaped + "$") else { return false }
        let path = url.path.isEmpty ? "/" : url.path
        let full = path + (url.query.map { "?" + $0 } ?? "")
        return regex.firstMatch(in: full, range: NSRange(full.startIndex..., in: full)) != nil
    }

    /// Whether this script runs on a page. With no URL yet (fresh tab)
    /// only match-less scripts run; the page gets re-checked on every
    /// navigation commit.
    func runs(on url: URL?) -> Bool {
        guard let url else { return matches.isEmpty && excludes.isEmpty }
        if excludes.contains(where: { Self.patternMatches($0, url: url) }) { return false }
        if matches.isEmpty { return true }
        return matches.contains(where: { Self.patternMatches($0, url: url) })
    }

    /// Decodes script bytes, tolerating UTF-16/Latin-1 files and a BOM,
    /// which some editors (notably on Windows) produce.
    static func decodeScript(_ data: Data) -> String? {
        for encoding in [String.Encoding.utf8, .utf16, .isoLatin1] {
            if var text = String(data: data, encoding: encoding) {
                if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
                return text
            }
        }
        return nil
    }

    /// Userscript metadata block (// ==UserScript== … // ==/UserScript==):
    /// @name becomes the extension name, @run-at document-start picks
    /// "Awal dokumen" timing, @match/@include limit the pages, @exclude
    /// removes pages.
    static func userscriptMeta(_ source: String) -> (name: String?, atStart: Bool, hasRunAt: Bool, matches: [String], excludes: [String]) {
        var name: String?
        var atStart = false
        var hasRunAt = false
        var matches: [String] = []
        var excludes: [String] = []
        for line in source.components(separatedBy: .newlines).prefix(50) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t == "// ==/UserScript==" { break }
            guard t.hasPrefix("//") else { continue }
            let body = t.dropFirst(2).trimmingCharacters(in: .whitespaces)
            // Split "@key value" on the first whitespace, so "@namespace"
            // is never mistaken for "@name" (the old prefix check did).
            let parts = body.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "@name": name = String(parts[1])
            case "@run-at": hasRunAt = true; atStart = parts[1].lowercased().contains("document-start")
            case "@match", "@include": matches.append(String(parts[1]))
            case "@exclude": excludes.append(String(parts[1]))
            default: break
            }
        }
        return (name, atStart, hasRunAt, matches, excludes)
    }

    /// The user's own "iOS Safari Gallery Unlock v5" userscript
    /// (pickfile.js), bundled verbatim so it never needs a manual
    /// import: it hijacks .click() on file inputs, strips the
    /// `capture` attribute, and swaps in a clean input so iOS Safari
    /// opens the photo gallery instead of the camera. Since v0.6.150
    /// it can run on EVERY site, but only the inspection LAN page
    /// gets it automatically; other sites need the switch on.
    /// Compression: the inspection LAN page always compresses
    /// automatically; the compress switch (default off) extends
    /// compression to every other site.
    /// and it can be switched off in AdBlock & Ekstensi like any
    /// other extension. Kept verbatim, header included.
    static func galleryUnlockSource(compress: Bool, galleryOn: Bool) -> String { return """
    // ==UserScript==
    // @name         iOS Safari Gallery Unlock v5 (Click Hijack)
    // @namespace    http://tampermonkey.net/
    // @version      5.0
    // @description  Mencegat .click() pada input file di memori dan menggantinya di Safari iOS
    // @match        *://*/*
    // @grant        none
    // @run-at       document-start
    // ==/UserScript==

    (function() {
        'use strict';

        // Baked in by the app from the "Kompres foto" switch. The
        // switch defaults OFF; the inspection LAN page compresses
        // automatically regardless of the switch. Other sites follow
        // the switch.
        var MDN_GALLERY_COMPRESS = \(compress);
        var MDN_SHOULD_COMPRESS = MDN_GALLERY_COMPRESS || location.hostname === '10.128.4.218';

        // Baked in by the app from the gallery switch. The switch
        // defaults OFF; the inspection LAN page always gets the
        // gallery hijack automatically. Other sites follow the switch.
        // When this page is not covered, install nothing at all.
        var MDN_GALLERY_ON = \(galleryOn);
        var MDN_GALLERY_HERE = MDN_GALLERY_ON || location.hostname === '10.128.4.218';
        if (!MDN_GALLERY_HERE) return;

        // 1. Blokir properti .capture di semua level
        const blockCaptureProp = (proto) => {
            try {
                Object.defineProperty(proto, 'capture', {
                    get: () => '',
                    set: () => {},
                    configurable: true
                });
            } catch (e) {}
        };
        blockCaptureProp(HTMLInputElement.prototype);

        const origSetAttr = Element.prototype.setAttribute;
        Element.prototype.setAttribute = function(name, val) {
            if (name && name.toLowerCase() === 'capture') return;
            return origSetAttr.apply(this, arguments);
        };

        // 2. Bajak method .click() tepat saat JS web mencoba membuka kamera
        const origClick = HTMLElement.prototype.click;
        HTMLElement.prototype.click = function() {
            if (this.tagName === 'INPUT' && this.type === 'file') {
                this.removeAttribute('capture');

                // Buat elemen input baru yang 100% bersih & tempel sementara ke body
                const cleanInput = document.createElement('input');
                cleanInput.type = 'file';
                cleanInput.accept = this.accept || 'image/*';
                if (this.multiple) cleanInput.multiple = true;
                cleanInput.style.cssText = 'position:fixed;top:-9999px;left:-9999px;opacity:0;';

                const originalInput = this;
                // Camera captures take far longer than gallery picks
                // (open camera, frame, confirm), and in that gap the
                // page can re-render and REPLACE this input: handing
                // the photo to the captured node then lands on a
                // detached element the page never reads — the photo
                // never loads, while fast gallery picks beat the
                // re-render and work. Mark the node and re-resolve
                // the LIVE input at handoff time.
                var marker = 'mjr' + Date.now() + Math.floor(Math.random() * 100000);
                try { originalInput.setAttribute('data-mjr-gallery', marker); } catch (eM) {}
                function findLiveInput() {
                    try {
                        var byMarker = document.querySelector('input[data-mjr-gallery="' + marker + '"]');
                        if (byMarker) return byMarker;
                    } catch (eQ) {}
                    if (document.contains(originalInput)) return originalInput;
                    try {
                        var all = document.querySelectorAll('input[type="file"]');
                        if (all.length === 1) return all[0];
                        for (var i = 0; i < all.length; i++) {
                            var c = all[i];
                            if (c.name === originalInput.name && c.accept === originalInput.accept) return c;
                        }
                    } catch (eR) {}
                    return originalInput;
                }
                cleanInput.addEventListener('change', function() {
                    var picked = cleanInput.files;
                    function handOff(fileList) {
                        var target = findLiveInput();
                        try {
                            // configurable: true is the repeat-pick fix:
                            // without it the own 'files' property defined
                            // on the first pick is non-configurable, so
                            // redefining it on the second pick throws and
                            // the page keeps the FIRST photo's FileList —
                            // the new photo never loads.
                            Object.defineProperty(target, 'files', {
                                value: fileList,
                                writable: true,
                                configurable: true
                            });
                        } catch (err) {}
                        // Also set the captured node, in case the page
                        // still holds a reference to it. Events fire only
                        // on the live node, so handlers never run twice.
                        if (target !== originalInput) {
                            try {
                                Object.defineProperty(originalInput, 'files', {
                                    value: fileList,
                                    writable: true,
                                    configurable: true
                                });
                            } catch (err2) {}
                        }
                        try { target.removeAttribute('data-mjr-gallery'); } catch (eC) {}

                        // Teruskan event ke handler Vue/React web aslinya
                        target.dispatchEvent(new Event('change', { bubbles: true }));
                        target.dispatchEvent(new Event('input', { bubbles: true }));
                        if (typeof target.onchange === 'function') {
                            target.onchange({ target: target });
                        }
                        cleanInput.remove();
                    }
                    if (!MDN_SHOULD_COMPRESS || !picked || !picked.length) { handOff(picked); return; }
                    var jobs = [];
                    for (var fi = 0; fi < picked.length; fi++) jobs.push(compressOne(picked[fi]));
                    Promise.all(jobs).then(function(results) {
                        try {
                            var dt = new DataTransfer();
                            for (var ri = 0; ri < results.length; ri++) dt.items.add(results[ri]);
                            handOff(dt.files);
                        } catch (eDT) { handOff(picked); }
                    }).catch(function() { handOff(picked); });
                });

                document.body.appendChild(cleanInput);
                return origClick.call(cleanInput);
            }
            return origClick.apply(this, arguments);
        };

        // Shrink a picked photo to a ~1600px JPEG so the page's
        // preview and upload stay fast. Anything that fails to decode
        // or re-encode falls back to the original file untouched, and
        // non-images pass through as-is. The re-encode drops the
        // original EXIF (including location) — the price of the speed,
        // and the switch in the extension panel turns it off.
        function compressOne(file) {
            return new Promise(function(resolve) {
                try {
                    var t = file.type || '';
                    if (t.indexOf('image/') !== 0) { resolve(file); return; }
                    if (typeof createImageBitmap !== 'function') { resolve(file); return; }
                    createImageBitmap(file, { imageOrientation: 'from-image' }).then(function(bmp) {
                        try {
                            var maxSide = 1600;
                            var scale = Math.min(1, maxSide / Math.max(bmp.width, bmp.height));
                            var cw = Math.max(1, Math.round(bmp.width * scale));
                            var ch = Math.max(1, Math.round(bmp.height * scale));
                            var cv = document.createElement('canvas');
                            cv.width = cw; cv.height = ch;
                            cv.getContext('2d').drawImage(bmp, 0, 0, cw, ch);
                            try { bmp.close(); } catch (eB) {}
                            cv.toBlob(function(blob) {
                                if (!blob) { resolve(file); return; }
                                var nm = file.name || 'foto.jpg';
                                var dot = nm.lastIndexOf('.');
                                var base = dot > 0 ? nm.slice(0, dot) : nm;
                                try { resolve(new File([blob], base + '.jpg', { type: 'image/jpeg' })); }
                                catch (eF) { resolve(file); }
                            }, 'image/jpeg', 0.85);
                        } catch (eD) { resolve(file); }
                    }).catch(function() { resolve(file); });
                } catch (eO) { resolve(file); }
            });
        }

        // 3. Indikator aktif (hanya di halaman inspection, supaya
        // tidak muncul di setiap web)
        if (location.hostname === '10.128.4.218') {
            window.addEventListener('DOMContentLoaded', () => {
                const badge = document.createElement('div');
                badge.textContent = 'Gallery v5 Ready';
                badge.style.cssText = 'position:fixed;bottom:8px;left:8px;background:rgba(255,149,0,0.9);color:#fff;font-size:10px;padding:3px 7px;border-radius:6px;z-index:999999;pointer-events:none;font-family:-apple-system,sans-serif;';
                document.body.appendChild(badge);
                setTimeout(() => badge.remove(), 3000);
            });
        }
    })();
    """ }

    /// Menyembunyikan postingan bersponsor/iklan di feed web
    /// Facebook, Instagram, Threads, X, TikTok, YouTube (kartu
    /// feed saja, bukan iklan di dalam pemutar video) dan Reddit.
    /// Hanya menyembunyikan elemen halaman (display:none) dari
    /// label "Disponsori"/"Sponsored"/"Ad"/"Iklan" — tidak
    /// memblokir domain apa pun. Label Facebook berubah-ubah,
    /// jadi ini best-effort dan perlu dicek di HP.
    static func feedAdHiderSource() -> String { return """
    (function () {
      var LABELS = ['sponsored', 'disponsori', 'bersponsor', 'promoted', 'dipromosikan', 'ad', 'iklan'];
      var RULES = [
        { host: 'facebook.com', depth: 7 },
        { host: 'instagram.com', depth: 6 },
        { host: 'threads.net', depth: 8 },
        { host: 'threads.com', depth: 8 },
        { host: 'x.com', depth: 6 },
        { host: 'twitter.com', depth: 6 },
        { host: 'tiktok.com', depth: 7 },
        { host: 'youtube.com', depth: 8 },
        { host: 'reddit.com', depth: 8 }
      ];
      var CONTAINER_SELECTORS = 'article, [data-testid="tweet"], [data-e2e="recommend-list-item-container"], ytd-rich-item-renderer, ytd-video-renderer, ytd-compact-video-renderer, shreddit-post, [data-testid="post-container"]';

      function hostRule() {
        var h = location.hostname.toLowerCase();
        for (var i = 0; i < RULES.length; i++) {
          if (h === RULES[i].host || h.endsWith('.' + RULES[i].host)) return RULES[i];
        }
        return null;
      }

      function trimText(s) {
        var start = 0, end = s.length;
        while (start < end && s.charAt(start) <= ' ') start++;
        while (end > start && s.charAt(end - 1) <= ' ') end--;
        return s.slice(start, end);
      }

      function isLabel(t) {
        if (t.length === 0 || t.length > 24) return false;
        return LABELS.indexOf(t) !== -1;
      }

      function findPost(el, rule) {
        var node = el;
        var depth = 0;
        while (node && node !== document.body && node.parentElement) {
          node = node.parentElement;
          depth++;
          if (node.matches) {
            try {
              if (node.matches(CONTAINER_SELECTORS)) return { node: node, trusted: true };
            } catch (e) { }
          }
          if (node.getAttribute && node.getAttribute('role') === 'article') return { node: node, trusted: true };
          if (depth >= rule.depth) return { node: node, trusted: false };
        }
        return null;
      }

      function hide(found) {
        var node = found.node;
        if (!node || node === document.body || node === document.documentElement) return;
        if (node.dataset && node.dataset.mjrFeedAd === '1') return;
        var tag = node.tagName;
        if (tag === 'MAIN' || tag === 'BODY' || tag === 'HTML') return;
        if (node.getAttribute && (node.getAttribute('role') === 'main' || node.getAttribute('role') === 'feed')) return;
        var nid = (node.id || '').toLowerCase();
        if (nid === 'app' || nid === 'root' || nid === '__next' || nid === '__nuxt' || nid === 'main') return;
        if (!found.trusted) {
          var r = node.getBoundingClientRect();
          if (r.height > window.innerHeight * 2.5 && r.height > 0) return;
          // Jangan sembunyikan wadah yang berisi postingan asli (v1.1.10):
          // walk-up 8 level dari label iklan bisa mendarat di wadah feed
          // selagi komentar belum ke-load — seluruh feed hilang (Reddit blank).
          try {
            if (node.querySelector && node.querySelector('shreddit-post, [data-testid="post-container"], article, [role="article"]')) return;
            if ((node.textContent || '').trim().length > 1000) return;
          } catch (eQ) {}
        }
        node.style.display = 'none';
        if (node.dataset) node.dataset.mjrFeedAd = '1';
        window.__mjrFeedAdsHidden = (window.__mjrFeedAdsHidden || 0) + 1;
      }

      function scanRoot(root, rule) {
        if (!root || root.nodeType !== 1) return;
        if (root.closest && root.closest('[data-mjr-feed-ad="1"]')) return;
        var walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, null);
        var textNode;
        var checked = 0;
        while ((textNode = walker.nextNode())) {
          if (checked > 8000) break;
          checked++;
          var t = trimText(textNode.data).toLowerCase();
          if (!isLabel(t)) continue;
          var holder = textNode.parentElement;
          if (!holder) continue;
          if (holder.closest && holder.closest('[data-mjr-feed-ad="1"]')) continue;
          var found = findPost(holder, rule);
          if (found) hide(found);
        }
      }

      var rule = hostRule();
      if (!rule) return;
      var pending = [];
      function scheduleScanFor(node) {
        pending.push(node);
        if (window.__mjrFeedAdTimer) return;
        window.__mjrFeedAdTimer = setTimeout(function () {
          window.__mjrFeedAdTimer = 0;
          var roots = pending;
          pending = [];
          for (var i = 0; i < roots.length; i++) {
            if (roots[i].isConnected) scanRoot(roots[i], rule);
          }
        }, 250);
      }

      function start() {
        scanRoot(document.body, rule);
        setTimeout(function () { scanRoot(document.body, rule); }, 1500);
        setTimeout(function () { scanRoot(document.body, rule); }, 4000);
        var observer = new MutationObserver(function (mutations) {
          var needsScan = false;
          for (var i = 0; i < mutations.length; i++) {
            var m = mutations[i];
            if (m.type === 'characterData') {
              var t = trimText(m.target.data || '').toLowerCase();
              if (isLabel(t) && m.target.parentElement) {
                var found = findPost(m.target.parentElement, rule);
                if (found) hide(found);
              }
            } else if (m.addedNodes && m.addedNodes.length) {
              for (var j = 0; j < m.addedNodes.length; j++) {
                if (m.addedNodes[j].nodeType === 1) {
                  pending.push(m.addedNodes[j]);
                  needsScan = true;
                }
              }
            }
          }
          if (needsScan && !window.__mjrFeedAdTimer) {
            window.__mjrFeedAdTimer = setTimeout(function () {
              window.__mjrFeedAdTimer = 0;
              var roots = pending;
              pending = [];
              for (var k = 0; k < roots.length; k++) {
                if (roots[k].isConnected) scanRoot(roots[k], rule);
              }
            }, 250);
          }
        });
        observer.observe(document.documentElement, { childList: true, subtree: true, characterData: true });
      }

      if (document.body) start();
      else document.addEventListener('DOMContentLoaded', function () { start(); });
    })();

    """ }

    static let builtins: [BrowserExtension] = [
        BrowserExtension(
            name: "Hide cookie banners",
            source: "(() => { document.querySelectorAll('[class*=\"cookie\"], [id*=\"cookie\"], [class*=\"consent\"], [id*=\"consent\"], [class*=\"gdpr\"], [id*=\"gdpr\"]').forEach(el => { el.style.display = 'none'; }); })();",
            enabled: true,
            builtin: true
        ),
        BrowserExtension(
            name: "Remove full-screen overlays",
            source: "(() => { document.querySelectorAll('*').forEach(el => { if (el.querySelector('input[type=\"password\"]')) return; const s = getComputedStyle(el); const r = el.getBoundingClientRect(); if (s.position === 'fixed' && r.height > window.innerHeight * 0.5) { el.style.display = 'none'; } }); })();",
            enabled: false,
            builtin: true
        ),
        BrowserExtension(
            name: "Gallery Unlock (Pick File)",
            source: BrowserExtension.galleryUnlockSource(compress: false, galleryOn: false),
            enabled: true,
            atDocumentStart: true,
            matches: ["*://*/*"],
            builtin: true
        ),
        BrowserExtension(
            name: "Auto Normal Inspeksi",
            source: BrowserExtension.autoNormalSource(),
            enabled: true,
            matches: ["*://10.128.4.218/*"],
            builtin: true
        ),
        BrowserExtension(
            name: "Sembunyikan Iklan Feed",
            source: BrowserExtension.feedAdHiderSource(),
            enabled: true,
            matches: ["*://*.facebook.com/*", "*://*.instagram.com/*", "*://*.threads.net/*", "*://*.threads.com/*", "*://*.x.com/*", "*://*.twitter.com/*", "*://*.tiktok.com/*", "*://*.youtube.com/*", "*://*.reddit.com/*"],
            builtin: true
        ),
    ]
}

struct BrowserBookmark: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var urlString: String

    static let defaults: [BrowserBookmark] = [
        BrowserBookmark(title: "Google", urlString: "https://www.google.com"),
        BrowserBookmark(title: "YouTube", urlString: "https://www.youtube.com"),
        BrowserBookmark(title: "GitHub", urlString: "https://github.com"),
        BrowserBookmark(title: "Wikipedia", urlString: "https://www.wikipedia.org"),
    ]
}

/// Satu seksi halaman awal: id stabil + saklar tampil. Judul dan
/// ikon diturunkan dari id supaya JSON lama tetap bisa dibaca.
struct StartPageSectionConfig: Identifiable, Codable, Equatable {
    var id: String
    var visible: Bool = true

    static let defaults: [StartPageSectionConfig] = [
        StartPageSectionConfig(id: "favorites"),
        StartPageSectionConfig(id: "privacy"),
        StartPageSectionConfig(id: "reading"),
        StartPageSectionConfig(id: "recent"),
        StartPageSectionConfig(id: "frequent"),
        StartPageSectionConfig(id: "recommended"),
    ]

    var title: String {
        switch id {
        case "favorites": return "Favorit"
        case "privacy": return "Laporan Privasi"
        case "reading": return "Daftar Bacaan"
        case "recent": return "Terakhir Dikunjungi"
        case "frequent": return "Sering Dikunjungi"
        case "recommended": return "Rekomendasi"
        case "saran": return "Saran"
        default: return id
        }
    }
    var icon: String {
        switch id {
        case "favorites": return "star"
        case "privacy": return "shield.lefthalf.filled"
        case "reading": return "glasses"
        case "recent": return "clock"
        case "frequent": return "chart.bar.fill"
        case "recommended": return "sparkles"
        case "saran": return "globe"
        default: return "square.grid.2x2"
        }
    }
}

struct BrowserSettings: Codable {
    var adBlockEnabled: Bool = true
    var customAdBlockEnabled: Bool = true
    /// Sembunyikan tab bar otomatis saat scroll ke bawah di tab
    /// Browser (v1.2.42, opsi di Pengaturan → Browser → Gestur):
    /// memakai sinyal yang sama dengan pil chrome yang menciut
    /// (scroll ke bawah + ambang 12pt/80pt), muncul lagi saat
    /// scroll ke atas. Default mati.
    var autoHideTabBarOnScroll: Bool = false
    // One filter per line. Forms: "ads.example.com", "||tracker.example", "*.adnxs.com",
    // "*banner*", or a raw regex between /.../. Lines starting with "@@" are allowlist entries.
    var customBlockFilters: [String] = ["||doubleclick.net", "||googlesyndication.com", "*popunder*", "*pop-up*"]
    var customAllowFilters: [String] = []
    /// Keputusan "selalu izinkan" kamera/mikrofon per situs (audit
    /// v1.2.46 browser M5). Kunci "<host>#camera" / "<host>#mic",
    /// nilai true = selalu izinkan. Penolakan TIDAK diingat — situs
    /// yang ditolak bertanya lagi tiap permintaan, supaya keputusan
    /// tolak tidak terkunci tanpa permukaan pengaturan untuk
    /// mencabutnya. Tab samaran tidak membaca/menulis peta ini.
    var mediaPermissions: [String: Bool] = [:]

    /// Grant yang diingat mencakup SEMUA jenis yang diminta saat ini.
    func isMediaGranted(host: String, camera: Bool, mic: Bool) -> Bool {
        let h = PasswordStore.normalizeHost(host)
        if camera, mediaPermissions["\(h)#camera"] != true { return false }
        if mic, mediaPermissions["\(h)#mic"] != true { return false }
        return camera || mic
    }

    mutating func rememberMediaGranted(host: String, camera: Bool, mic: Bool) {
        let h = PasswordStore.normalizeHost(host)
        if camera { mediaPermissions["\(h)#camera"] = true }
        if mic { mediaPermissions["\(h)#mic"] = true }
    }
    var extensions: [BrowserExtension] = BrowserExtension.builtins
    /// Builtin-extension seeding marker. 0 = saved settings predate
    /// builtin seeding: loadBrowserSettings appends any builtin
    /// missing by name once, then stores 1, so a builtin the user
    /// deletes stays deleted instead of resurrecting every launch.
    var builtinSeedVersion: Int = 0
    /// Gallery Unlock: shrink picked photos to a ~1600px JPEG before
    /// handing them to the page. Defaults OFF; the inspection LAN
    /// page (10.128.4.218) always compresses automatically. The
    /// switch extends compression to every other site.
    var galleryUnlockCompress: Bool = false
    /// Gallery Unlock on every site except the inspection LAN page
    /// (which is always on). Defaults OFF; the switch extends the
    /// gallery hijack to all other sites.
    var galleryUnlockAllSites: Bool = false
    var homePage: String = "https://www.google.com"
    var desktopMode: Bool = false
    // Kept only so saved settings from the old "Desktop site" switch still
    // decode; loadBrowserSettings migrates it once to the preset below.
    // The preset is the only source of the user agent now.
    // Ready-made user-agent template id ("default" = WebKit's own UA).
    var userAgentPreset: String = UserAgentPreset.default.rawValue

    /// The override UA for the selected template, or nil for WebKit's own.
    var effectiveUserAgent: String? {
        UserAgentPreset(rawValue: userAgentPreset)?.uaString
    }

    /// www-insensitive, subdomain-aware match against a per-site list,
    /// the same rule the zoom and host-list toggles use.
    private func siteEntryMatches(_ host: String, _ entry: String) -> Bool {
        func bare(_ s: String) -> String {
            var h = BrowserSession.cleanHostEntry(s)
            if h.hasPrefix("www.") { h = String(h.dropFirst(4)) }
            return h
        }
        let h = bare(host), b = bare(entry)
        return !b.isEmpty && (h == b || h.hasSuffix("." + b))
    }

    func isSiteConfigEnabled(for host: String) -> Bool {
        siteConfigEnabled.contains { siteEntryMatches(host, $0) }
    }

    func siteUAOverride(for host: String) -> UserAgentPreset? {
        guard isSiteConfigEnabled(for: host) else { return nil }
        for (key, rawValue) in siteUserAgent where siteEntryMatches(host, key) {
            if let preset = UserAgentPreset(rawValue: rawValue) { return preset }
        }
        return nil
    }

    func isSiteDesktopMode(for host: String) -> Bool {
        isSiteConfigEnabled(for: host) && siteDesktopMode.contains { siteEntryMatches(host, $0) }
    }

    func areSiteImagesBlocked(for host: String) -> Bool {
        isSiteConfigEnabled(for: host) && siteImagesBlocked.contains { siteEntryMatches(host, $0) }
    }

    func isSiteJavaScriptBlocked(for host: String) -> Bool {
        isSiteConfigEnabled(for: host) && siteJavaScriptBlocked.contains { siteEntryMatches(host, $0) }
    }
    var searchEngine: String = "Google"
    // Media: background playback (incl. YouTube) + Picture in Picture.
    // Both default ON and can be switched off in settings.
    var backgroundPlayback: Bool = true
    var pictureInPicture: Bool = true
    /// Automatic in-page media detection (the floating film button
    /// + auto scan after page load). Default ON. Off = no automatic
    /// scans and no floating button; the ⋯ menu's manual
    /// "Cari video & media" still works on demand.
    var mediaDetectionEnabled: Bool = true
    // Content settings.
    var blockPopups: Bool = true
    var linkPreview: Bool = true
    var detectAddresses: Bool = true
    var webInspector: Bool = true
    // DevTools entry point: when on, the floating DevTools button and
    // the ⋯-menu entry appear in the browser; off hides both.
    var showDevToolsButton: Bool = true
    // Timer bypass: speed up countdown waits on download pages.
    // On by default since v1.0.65; the one-time migration in
    // loadBrowserSettings turns it on for existing installs too.
    var skipTimers: Bool = true
    /// One-time migration marker: v1.0.65 turned the bypass on for
    /// existing installs (see loadBrowserSettings). The switch itself
    /// stays fully user-controllable afterwards.
    var skipTimersDefaultApplied: Bool = false
    /// Mode timer bypass (v1.0.70, lihat TimerBypassMenuView).
    /// Default .virtualClock = perilaku v1.0.69 persis.
    var timerBypassMode: TimerBypassMode = .virtualClock
    /// Otomatis klik tombol "Get Link" setelah timer dilewati (v1.0.70).
    /// Default false — Ruslim mengetuk Get Link sendiri.
    var autoClickGetLink: Bool = false
    // Freeze timers: on these hosts, page timers (setTimeout/setInterval)
    // never fire — countdown/trial timers stop instead of speeding up.
    // Hosts, e.g. ["example.com"]; subdomains match too.
    var freezeTimerHosts: [String] = []
    // Compatibility mode hosts (e.g. DRM video sites like cubmu.com):
    // on these pages AdBlock rules, userscripts and the desktop user
    // agent are switched off, because they can break license/key
    // requests and player code. The page itself still runs in WKWebView.
    var drmCompatHosts: [String] = []
    // Per-site zoom (Safari-style): clean host -> scale, 1.0 = 100%.
    // Steps of 0.1 within 0.5...2.0; hosts without an entry use 100%.
    // Persisted with the rest of the settings, so old saved JSON (without
    // this key) still decodes via the default.
    var siteZoom: [String: Double] = [:]
    // No-redirect mode: download clicks go straight to the final link,
    // cross-host popups are dropped.
    var noRedirects: Bool = true
    // Reynard/Firefox-style privacy, adapted to WebKit (no jailbreak):
    // Enhanced Tracking Protection level: "off" | "standard" | "strict".
    var trackingProtection: String = "standard"
    // Firefox HTTPS-Only mode: upgrade http:// main-frame navigations
    // to https:// (local/LAN hosts are left alone).
    var httpsOnly: Bool = false
    // Hosts exempt from tracking protection / blocking.
    var siteExceptions: [String] = []

    // Per-site configuration (Via-style Site configuration screen, opened
    // from the shield popup): the master switch + per-host overrides.
    // A missing entry means "follow the global default".
    var siteConfigEnabled: [String] = []
    var siteUserAgent: [String: String] = [:]
    var siteDesktopMode: [String] = []
    var siteImagesBlocked: [String] = []
    var siteJavaScriptBlocked: [String] = []
    // Browser gestures (Reynard lets each gesture be toggled individually).
    var gestureEdgeSwipe: Bool = true
    var gesturePullRefresh: Bool = true
    var gestureHardReload: Bool = true
    /// Geser pill alamat kiri/kanan = pindah tab browser (v1.2.0+1).
    var gesturePillTabSwipe: Bool = true
    var bookmarks: [BrowserBookmark] = BrowserBookmark.defaults
    /// Urutan + visibilitas seksi halaman awal (Favorit, Laporan
    /// Privasi, Daftar Bacaan, Terakhir Dikunjungi, Sering
    /// Dikunjungi, Rekomendasi), diatur dari tombol Edit di
    /// halaman awal. ID yang tidak dikenal diabaikan saat render.
    var startPageSections: [StartPageSectionConfig] = StartPageSectionConfig.defaults
    // Ask AI: provider id ("Gemini", "ChatGPT", "Claude", "Muse", "Custom") + model per provider.
    // API keys are NOT stored here — see KeychainHelper in BrowserAI.swift.
    // "Custom" is any OpenAI-compatible chat/completions endpoint (own
    // proxy/gateway); its base URL lives in aiCustomEndpoint.
    var aiProvider: String = "Gemini"
    var aiModels: [String: String] = [
        "Gemini": "gemini-3.8-flash",
        "ChatGPT": "gpt-6-luna",
        "Claude": "claude-haiku-4-5",
        "Custom": "deepseek-v4.1-flash",
    ]
    var aiCustomEndpoint: String = "https://balitechsolution.com/v3"
    // Model discovery: ids read from the provider's own GET /models
    // endpoint (aiDiscoveredModels, refreshed by "Muat model dari
    // server") and ids the user typed in themselves (aiCustomModels,
    // unlimited). Both are keyed by provider rawValue and defaulted so
    // older saved settings still decode. aiModelsFetchedAt records the
    // last successful fetch per provider (unix time).
    var aiDiscoveredModels: [String: [String]] = [:]
    var aiCustomModels: [String: [String]] = [:]
    var aiModelsFetchedAt: [String: Double] = [:]
    // Provider for the dedicated AI chat tab. Separate from aiProvider
    // (the Ask AI sheet): the chat tab defaults to the OpenAI-compatible
    // Custom endpoint.
    var aiChatProvider: String = "Custom"

    /// Agent mode in the AI chat tab: when on, the model may call the
    /// app's own tools (files, downloads, tabs, URL fetch) on
    /// OpenAI-shape providers. Defaulted so older saved settings
    /// still decode.
    var aiAgentToolsEnabled: Bool = true
}

// MARK: - User-agent templates ("tinggal pilih")

/// Ready-made user-agent strings. `.default` means no override: WKWebView
/// sends its own UA (mobile Safari on this device).
enum UserAgentPreset: String, CaseIterable, Identifiable {
    case `default`, iphone, ipad, mac, chromeWindows, chromeAndroid, firefoxWindows
    var id: String { rawValue }
    var label: String {
        switch self {
        case .default: return "Default (perangkat ini)"
        case .iphone: return "Safari iPhone"
        case .ipad: return "Safari iPad"
        case .mac: return "Safari Mac (desktop)"
        case .chromeWindows: return "Chrome Windows (desktop)"
        case .chromeAndroid: return "Chrome Android"
        case .firefoxWindows: return "Firefox Windows (desktop)"
        }
    }
    var uaString: String? {
        switch self {
        case .default: return nil
        case .iphone: return "Mozilla/5.0 (iPhone; CPU iPhone OS 17_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1"
        case .ipad: return "Mozilla/5.0 (iPad; CPU OS 17_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1"
        case .mac: return "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_6) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"
        case .chromeWindows: return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
        case .chromeAndroid: return "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36"
        case .firefoxWindows: return "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:128.0) Gecko/20100101 Firefox/128.0"
        }
    }
}

// MARK: - Search engines (Google is the default)

enum SearchEngine {
    static let all = ["Google", "DuckDuckGo", "Bing", "Yahoo", "Ecosia", "Brave"]

    static func searchURL(for engine: String, query: String) -> URL? {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        switch engine {
        case "DuckDuckGo": return URL(string: "https://duckduckgo.com/?q=\(q)")
        case "Bing": return URL(string: "https://www.bing.com/search?q=\(q)")
        case "Yahoo": return URL(string: "https://search.yahoo.com/search?p=\(q)")
        case "Ecosia": return URL(string: "https://www.ecosia.org/search?q=\(q)")
        case "Brave": return URL(string: "https://search.brave.com/search?q=\(q)")
        default: return URL(string: "https://www.google.com/search?q=\(q)")
        }
    }
}

// MARK: - Small helpers

extension Color {
    init(hex: Int) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

enum RelativeTime {
    static func ago(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "id_ID")
        f.unitsStyle = .full
        return f.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Ad-block rule compilation

enum AdBlockRules {
    /// Snapshot date of the bundled Ghostery filter lists (EasyList +
    /// EasyPrivacy, converted to WKContentRuleList JSON by
    /// tools/build-ghostery-rules.py). Part of the compiled-list
    /// identifiers, so a refreshed snapshot recompiles instead of
    /// reusing a stale cached list.
    static let ghosterySnapshot = "2026-11-22"
    static let ghosteryChunkCount = 7
    static let ghosteryNetworkChunkCount = 6

    /// Built-in block patterns (domains/substrings). Only a last-resort
    /// fallback now: the bundled Ghostery lists carry the real blocking.
    static let builtinPatterns: [String] = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com",
        "adnxs.com", "criteo.com", "taboola.com", "outbrain.com",
        "adsystem.com", "amazon-adsystem.com", "moatads.com",
        "scorecardresearch.com", "quantserve.com", "adsrvr.org",
        "pubmatic.com", "rubiconproject.com", "openx.net",
        "googletagmanager.com/gtag", "facebook.com/tr",
        "doubleclick.net", "ads.yahoo.com", "advertising.com",
    ]

    /// Well-known tracker/analytics domains, blocked only as
    /// third-party loads when tracking protection is "strict"
    /// (Firefox Strict mode behaviour, adapted to content rules).
    static let strictTrackerDomains: [String] = [
        "google-analytics.com", "googletagmanager.com", "gstatic.com",
        "facebook.net", "facebook.com/tr", "connect.facebook.net",
        "scorecardresearch.com", "quantserve.com", "hotjar.com",
        "mixpanel.com", "segment.io", "segment.com", "amplitude.com",
        "newrelic.com", "nr-data.net", "fullstory.com", "crazyegg.com",
        "matomo.cloud", "piwik.pro", "yandex.ru/metrika",
        "doubleclick.net", "googlesyndication.com", "adservice.google.com",
        "bat.bing.com", "clarity.ms", "tiktok.com", "snapchat.com",
        "linkedin.com/px", "twitter.com/i", "pinterest.com",
        "criteo.com", "taboola.com", "outbrain.com",
    ]

    /// Ad domains the bundled Ghostery snapshot (2026-11-22) does not
    /// cover as network blocks: a live check of fdown.net found an ad
    /// iframe served from googleads.g.doubleclick.net, and the snapshot
    /// only blocks ad/fls/td.doubleclick.net subdomains — no generic
    /// doubleclick.net rule and no g.doubleclick.net rule. SnapSave
    /// (snapsave.app) then showed the same gap for AdSense Auto Ads:
    /// its ADVERTISEMENT slot and full-screen vignette interstitial are
    /// served by the AdSense script (pagead2.googlesyndication.com /
    /// tpc.googlesyndication.com) plus the funding-choices/vignette
    /// infrastructure, so those hosts are blocked here too, along with
    /// the pop/interstitial networks downloader sites commonly fall
    /// back to. These are applied as always-on dynamic rules (not the
    /// builtin fallback, which only loads if every Ghostery chunk
    /// fails to compile).
    static let extraAdDomains: [String] = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com",
        "adservice.google.com", "googletagservices.com",
        "g.doubleclick.net", "static.doubleclick.net",
        "tpc.googlesyndication.com", "fundingchoicesmessages.google.com",
        "adsterra.com", "monetag.com", "propellerads.com",
        "popads.net", "exoclick.com", "adcash.com",
    ]

    /// Cosmetic selectors for ad iframes, hidden whatever domain serves
    /// them: the fdown.net ad is an <iframe name="Advertisement">, and
    /// the snapshot only has title-based iframe selectors. The SnapSave
    /// AdSense units add the adsbygoogle <ins>, the aswift_/google_ads
    /// containers and data-ad-client slots, which the network block
    /// alone leaves behind as an empty grey ADVERTISEMENT box — the
    /// JS overlay remover below collapses that leftover box.
    static let adIframeSelectors: [String] = [
        "iframe[name=\"Advertisement\"]", "iframe[name=\"advertisement\"]",
        "iframe[title=\"Advertisement\"]", "iframe[aria-label=\"Advertisement\"]",
        "iframe[id^=\"google_ads_iframe\"]", "iframe[id*=\"google_ads\"]",
        "iframe[src*=\"doubleclick.net\"]", "iframe[src*=\"googlesyndication.com\"]",
        "iframe[src*=\"googleadservices.com\"]", "iframe[src*=\"tpc.googlesyndication.com\"]",
        "iframe[src*=\"g.doubleclick.net\"]",
        "ins.adsbygoogle", "ins[data-ad-client]", "[data-ad-client]",
        "div[id^=\"aswift_\"]", "div[id^=\"google_ads\"]", "div[id^=\"div-gpt-ad\"]",
        "div[id^=\"google_ads\"]",
    ]

    /// Host-level ad-domain test for navigation policy: a tap or a
    /// script-opened window whose destination host is a known ad host
    /// is dropped outright, whatever navigationType WebKit reports.
    /// Only extraAdDomains (bare ad hosts) is used here — the builtin
    /// substring patterns include paths like "facebook.com/tr" whose
    /// bare domain must never be blocked as a navigation destination.
    static func isAdHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        for domain in extraAdDomains {
            if host == domain || host.hasSuffix("." + domain) { return true }
        }
        return false
    }

    static func escapeRegex(_ s: String) -> String {
        let specials = "\\.^$|?*+()[]{}"
        return s.map { specials.contains($0) ? "\\\($0)" : String($0) }.joined()
    }

    /// Convert one user filter line into a url-filter regex, or nil to skip it.
    static func regex(for filter: String) -> String? {
        var f = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !f.isEmpty, !f.hasPrefix("!"), !f.hasPrefix("#") else { return nil }
        if f.hasPrefix("@@") { f = String(f.dropFirst(2)) }
        if f.hasPrefix("/") && f.hasSuffix("/") && f.count > 2 {
            return String(f.dropFirst().dropLast())
        }
        if f.hasPrefix("||") {
            let domain = String(f.dropFirst(2)).split(separator: "/").first.map(String.init) ?? ""
            guard !domain.isEmpty else { return nil }
            return ".*://([^/]*\\.)?" + escapeRegex(domain) + "([/?#].*)?$"
        }
        // Wildcards: escape, then turn \* into .*
        let escaped = escapeRegex(f).replacingOccurrences(of: "\\*", with: ".*")
        return ".*" + escaped + ".*"
    }

    /// User rules from settings: custom block filters, then the allowlist
    /// last (ignore-previous-rules only cancels earlier rules, and these
    /// are appended after the Ghostery rules in every chunk).
    static func dynamicRules(settings: BrowserSettings) -> [[String: Any]] {
        var rules: [[String: Any]] = []
        func blockRule(pattern: String) -> [String: Any] {
            ["trigger": ["url-filter": pattern, "resource-type": ["script", "image", "xmlhttprequest", "media", "font", "websocket"]],
             "action": ["type": "block"]]
        }
        func allowRule(pattern: String) -> [String: Any] {
            ["trigger": ["url-filter": pattern],
             "action": ["type": "ignore-previous-rules"]]
        }
        if settings.customAdBlockEnabled {
            for line in settings.customBlockFilters {
                if let r = regex(for: line) { rules.append(blockRule(pattern: r)) }
            }
        }
        // Hardened ad-domain blocks + ad-iframe hiding (see
        // extraAdDomains/adIframeSelectors). Unlike blockRule above,
        // these also cover document/popup loads so ad iframes and
        // popups are stopped, not just their scripts and images.
        if settings.adBlockEnabled {
            for domain in extraAdDomains {
                let pattern = ".*://([^/]*\\.)?" + escapeRegex(domain) + "([/?#].*)?$"
                rules.append(["trigger": ["url-filter": pattern,
                                          "resource-type": ["document", "script", "image", "xmlhttprequest", "media", "font", "websocket", "popup", "style-sheet"]],
                              "action": ["type": "block"]])
            }
            for selector in adIframeSelectors {
                rules.append(["trigger": ["url-filter": ".*"],
                              "action": ["type": "css-display-none", "selector": selector]])
            }
        }
        // Strict tracking protection: block known trackers, but only
        // when loaded by another site (load-type third-party), so a
        // site's own first-party scripts keep working.
        if settings.trackingProtection == "strict" {
            for domain in strictTrackerDomains {
                let pattern = ".*://([^/]*\\.)?" + escapeRegex(domain) + "([/?#].*)?$"
                rules.append(["trigger": ["url-filter": pattern, "load-type": ["third-party"],
                                          "resource-type": ["script", "image", "xmlhttprequest", "media", "font", "websocket"]],
                              "action": ["type": "block"]])
            }
        }
        // Per-site image blocking (Site configuration): image loads are
        // blocked only while the top page is one of the listed hosts.
        // These come before the allowlist/exception rules so an explicit
        // allowlist entry can still win, like everywhere else.
        for host in settings.siteImagesBlocked where settings.isSiteConfigEnabled(for: host) {
            var h = BrowserSession.cleanHostEntry(host)
            if h.hasPrefix("www.") { h = String(h.dropFirst(4)) }
            guard !h.isEmpty else { continue }
            let patterns = ["*://" + h + "/*", "*://*." + h + "/*"]
            rules.append(["trigger": ["url-filter": ".*", "resource-type": ["image"], "if-top-url": patterns],
                          "action": ["type": "block"]])
        }
        for line in settings.customAllowFilters {
            if let r = regex(for: line) { rules.append(allowRule(pattern: r)) }
        }
        // Per-site exceptions (allowlist, last so they win): a bare host
        // matches that host and its subdomains only.
        for host in settings.siteExceptions {
            let h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !h.isEmpty else { continue }
            let pattern = ".*://([^/]*\\.)?" + escapeRegex(h) + "([/?#].*)?$"
            rules.append(allowRule(pattern: pattern))
        }
        return rules
    }

    static func bundledChunk(_ index: Int) -> [[String: Any]]? {
        guard let url = Bundle.main.url(forResource: "ghostery-rules-\(index)", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let rules = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        return rules
    }

    /// Stable hash (FNV-1a) for compiled-list identifiers: Swift's
    /// hashValue is randomised per launch, so it cannot key the store.
    static func stableHash(_ s: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    static func compile(settings: BrowserSettings, completion: @escaping ([WKContentRuleList]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let dynamic = dynamicRules(settings: settings)
            if !settings.adBlockEnabled, dynamic.isEmpty {
                completion([])
                return
            }
            let dynamicJSON = (try? JSONSerialization.data(withJSONObject: dynamic))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            let tag = stableHash(dynamicJSON)

            // Candidate rule sets, best first: full Ghostery lists, then
            // network-only, then the tiny built-in patterns. Each set is
            // an array of chunks; the user rules are appended to every
            // chunk so the allowlist cancels Ghostery blocks too.
            var attempts: [[[[String: Any]]]] = []
            if settings.adBlockEnabled {
                var full: [[[String: Any]]] = []
                for i in 1...ghosteryChunkCount {
                    guard let chunk = bundledChunk(i) else { break }
                    full.append(chunk + dynamic)
                }
                if full.count == ghosteryChunkCount { attempts.append(full) }
                var network: [[[String: Any]]] = []
                for i in 1...ghosteryNetworkChunkCount {
                    guard let chunk = bundledChunk(i) else { break }
                    network.append(chunk + dynamic)
                }
                if network.count == ghosteryNetworkChunkCount { attempts.append(network) }
            }
            let builtin = builtinPatterns.map { pattern -> [String: Any] in
                ["trigger": ["url-filter": ".*" + escapeRegex(pattern) + ".*",
                             "resource-type": ["script", "image", "xmlhttprequest", "media", "font", "websocket"]],
                 "action": ["type": "block"]]
            }
            attempts.append([(settings.adBlockEnabled ? builtin : []) + dynamic])

            let store = WKContentRuleListStore.default()!
            func loadChunk(_ rules: [[String: Any]], identifier: String, completion: @escaping (WKContentRuleList?) -> Void) {
                store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in
                    if let list { completion(list); return }
                    guard let data = try? JSONSerialization.data(withJSONObject: rules),
                          let json = String(data: data, encoding: .utf8) else {
                        completion(nil)
                        return
                    }
                    store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, _ in
                        completion(list)
                    }
                }
            }
            func tryAttempt(_ index: Int) {
                guard index < attempts.count else {
                    completion([])
                    return
                }
                let chunks = attempts[index]
                var lists: [WKContentRuleList?] = Array(repeating: nil, count: chunks.count)
                var failed = false
                let lock = NSLock()
                let group = DispatchGroup()
                for (i, chunk) in chunks.enumerated() {
                    group.enter()
                    loadChunk(chunk, identifier: "mjr-ghostery-\(ghosterySnapshot)-\(i)-\(tag)") { list in
                        lock.lock()
                        if let list { lists[i] = list } else { failed = true }
                        lock.unlock()
                        group.leave()
                    }
                }
                group.notify(queue: .global(qos: .userInitiated)) {
                    if !failed {
                        completion(lists.compactMap { $0 })
                    } else {
                        tryAttempt(index + 1)
                    }
                }
            }
            tryAttempt(0)
        }
    }

    /// Compiles the declarativeNetRequest rules of enabled imported
    /// WebExtensions into content-rule lists, independent of the
    /// Ghostery/AdBlock switch (each extension has its own toggle).
    /// Empty when no enabled extension carries rules.
    static func compileExtensionRules(settings: BrowserSettings, completion: @escaping ([WKContentRuleList]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let jsons = settings.extensions
                .filter { $0.enabled && $0.imported }
                .compactMap(\.dnrRulesJSON)
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard !jsons.isEmpty else {
                completion([])
                return
            }
            let store = WKContentRuleListStore.default()!
            var lists: [WKContentRuleList?] = Array(repeating: nil, count: jsons.count)
            let lock = NSLock()
            let group = DispatchGroup()
            for (i, json) in jsons.enumerated() {
                group.enter()
                let identifier = "mjr-ext-\(stableHash(json))"
                store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in
                    if let list {
                        lock.lock(); lists[i] = list; lock.unlock()
                        group.leave()
                        return
                    }
                    store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, _ in
                        lock.lock(); if let list { lists[i] = list }; lock.unlock()
                        group.leave()
                    }
                }
            }
            group.notify(queue: .global(qos: .userInitiated)) {
                completion(lists.compactMap { $0 })
            }
        }
    }
}

// MARK: - Tabs, groups & session

enum OverviewMode {
    case tabs
    case privateTabs
    case groups
}

struct BrowserTabGroup: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var colorHex: Int = 0x34C759
    var createdAt: Date = Date()
    var tabIDs: [UUID] = []

    var color: Color { Color(hex: colorHex) }

    static let presetColors: [Int] = [
        0x34C759, 0xFF9F0A, 0xFF375F, 0x0A84FF,
        0xBF5AF2, 0xFFD60A, 0x64D2FF, 0xFF453A,
    ]
}

struct BrowserTabState: Identifiable {
    var id: UUID = UUID()
    var title: String = "New Tab"
    var urlString: String = ""
    var progress: Double = 0
    var isLoading: Bool = false
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var pendingURL: URL?
    var isIncognito: Bool = false
    var groupID: UUID? = nil
    var lastUsedAt: Date = Date()
    /// NSURLError code of the last main-frame load failure, or nil
    /// when the tab loaded fine. Only the code is stored: the view
    /// renders the message in the language selected in Settings
    /// (id/en/ar/fr/de/ja). Shown as a bottom sheet over a dimmed
    /// page — without it a DNS-blocked page just sits there blank
    /// with no explanation at all.
    var loadErrorCode: Int? = nil
    /// HTTP error status of the last main-frame response (404, 403,
    /// 500, …), or nil when the page loaded with a success status.
    /// The browser shows its own aesthetic error page for it; the
    /// server's own error page stays underneath and can be revealed.
    var httpErrorCode: Int? = nil

    var showsStartPage: Bool { pendingURL == nil && urlString.isEmpty }
    var host: String { URL(string: urlString)?.host ?? "" }
    var displayTitle: String {
        if !title.isEmpty, title != "New Tab" { return title }
        return host.isEmpty ? "Tab Baru" : host
    }
}

/// A persisted open tab: identity, title, URL, group and recency only.
/// Runtime state (progress, loading, back/forward history) is not
/// saved — a restored tab reloads its URL fresh when the browser
/// opens again. Private (incognito) tabs are never persisted.
struct SavedBrowserTab: Codable {
    var id: UUID
    var title: String
    var urlString: String
    var groupID: UUID?
    var lastUsedAt: Date
}

struct SavedBrowserSession: Codable {
    var tabs: [SavedBrowserTab]
    var groups: [BrowserTabGroup]
    var selectedID: UUID
}

final class BrowserSession: ObservableObject {
    @Published var tabs: [BrowserTabState] = [BrowserTabState()]
    @Published var selectedID: UUID = UUID()
    /// Tabs closed with Cmd+W / the x button (v1.1.20, Fase 9): the last
    /// 10 non-incognito tabs with a real URL, so Cmd+Shift+T can reopen
    /// them. Start-page and incognito tabs are never recorded.
    @Published var closedTabs: [SavedBrowserTab] = []
    @Published var blockedStatus: String = "AdBlock: compiling…"
    @Published var groups: [BrowserTabGroup] = []
    @Published var thumbnails: [UUID: UIImage] = [:]
    @Published var overviewMode: OverviewMode = .tabs
    var webViews: [UUID: WKWebView] = [:]
    // Pending navigations already handed to a WKWebView: updateUIView must
    // not re-issue load() for them, or bare domains (whose committed URL
    // gains a trailing slash) reload forever and the page never finishes.
    var loadingPending: [UUID: URL] = [:]
    // Latest settings, kept in sync by applyRulesAndScripts, for delegate
    // callbacks that do not receive the view's settings value.
    var latestSettings = BrowserSettings()
    // Scroll-indicator bottom padding for every web view (the scroll
    // bar track ends above the floating navbar). The CONTENT clearance
    // that used to live here as a bottom contentInset moved into the
    // page itself (body padding-bottom, set by the bottom-bar lift
    // script): a bottom contentInset lets the page scroll past the
    // content-based scroll limit, but WebKit's sticky range ends at
    // that limit — a sticky header froze mid-page on the inspection
    // site (Dec 2026: stuck only to scrollY 211 = contentHeight -
    // viewportHeight, Safari without the inset was fine). Set from
    // the browser view's GeometryReader: real bottom safe-area inset
    // + navbar lift + navbar height.
    var bottomScrollInset: CGFloat = 120 {
        // v1.2.35: didSet jalan walau nilai yang di-assign sama
        // persis — tanpa guard ini, tiap frame animasi chrome
        // (ChromeStackHeightKey berubah per frame saat chromeCollapsed
        // flip karena scroll) memicu applyScrollInsets() +
        // evaluateJavaScript ke semua tab di tengah scroll, dan scroll
        // halaman tersendat sampai seperti beku. Hanya teruskan
        // kalau nilainya benar-benar berubah.
        didSet { if bottomScrollInset != oldValue { applyScrollInsets() } }
    }
    /// Chrome height actually pushed to the bottom-bar lift script: the
    /// real overlap between the web viewport and the floating navbar,
    /// measured by the browser view. Defaults to the scroll inset until
    /// the first measurement lands.
    var chromeLiftPx: CGFloat = 120

    /// Top edge of the floating navbar in web-view coordinates,
    /// measured by the browser view alongside the overlap (see
    /// refreshChromeOverlap). Planted into the page as
    /// window.__mjrPillTop so the lift script's button-clearance
    /// math uses the real pill top instead of deriving it from the
    /// overlap (which read ~34pt low: the bottom safe-area inset).
    var pillTopPx: CGFloat = 0

    func applyScrollInsets() {
        for webView in webViews.values {
            // The root ignores the bottom safe area, so the system would
            // reset the bottom inset to zero on every safe-area update and
            // the final rows would hide behind the navbar again. Own the
            // insets instead; the top still follows the real safe area.
            // The bottom contentInset is the SAFE AREA ONLY: a larger
            // bottom inset extends scrolling past the content, but
            // WebKit ends the sticky range at the content-based scroll
            // limit, so sticky headers froze mid-page (inspection site,
            // Dec 2026). The chrome clearance for the last rows now
            // lives in the page as body padding (lift script), which
            // extends the content itself, so sticky keeps working.
            let top = webView.safeAreaInsets.top
            webView.scrollView.contentInsetAdjustmentBehavior = .never
            webView.scrollView.contentInset = UIEdgeInsets(top: top, left: 0, bottom: webView.safeAreaInsets.bottom, right: 0)
            webView.scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: top, left: 0, bottom: bottomScrollInset, right: 0)
            // Fixed/sticky bottom bars ignore the scroll inset, so push
            // the same height to the lift script (bottomBarLiftScript).
            pushBottomBarLift(to: webView)
        }
    }
    /// The web page's color scheme must follow the app theme, not
    /// whatever the WKWebView inherited when it was created: without
    /// an explicit override, a page loaded under Premium Dark keeps
    /// reporting prefers-color-scheme: dark after the theme is
    /// switched, so Google stays dark. System (.unspecified) follows
    /// the iPhone's own appearance.
    static func webInterfaceStyle(for themeName: String) -> UIUserInterfaceStyle {
        switch themeName {
        case "dark", "metro", "breeze", "highContrast", "premiumDark": return .dark
        case "light", "classic", "luna", "aero", "aqua", "adwaita", "premiumLight": return .light
        default: return .unspecified
        }
    }

    func applyWebInterfaceStyle(_ style: UIUserInterfaceStyle) {
        for webView in webViews.values {
            webView.overrideUserInterfaceStyle = style
        }
    }
    // History recording (set by the browser view; skipped for private tabs).
    var onHistoryRecord: ((String, String) -> Void)?
    private var lastHistoryURL: [UUID: String] = [:]
    var onDownloadCaptured: ((URL, String?) -> Void)?
    var onMediaFound: (([GrabbedMedia]) -> Void)?
    // Link long-press menu actions (set by the browser view).
    var onBookmarkAdd: ((String, String) -> Void)?
    var onReadingListAdd: ((String, String) -> Void)?
    // DevTools (F12) state, fed by the in-page bridge script.
    var onDevToolsMessage: ((UUID, [String: Any]) -> Void)?
    // Saved logins (password manager): messages from the in-page login
    // bridge script, and the UI state they drive. Kept on the session
    // (like the DevTools logs) so the script callback never captures
    // the browser view itself.
    var onLoginMessage: ((UUID, [String: Any]) -> Void)?
    var onBlockStatsMessage: ((UUID, [String: Any]) -> Void)?
    // Terabox share button (in-page): the share URL it posts, delivered
    // to the browser view so the Terabox downloader opens prefilled.
    var onTeraboxShare: ((String) -> Void)?
    @Published var pendingSavePrompt: SaveLoginPrompt?
    @Published var autofillOffer: AutofillOffer?
    /// Permintaan kamera/mikrofon yang menunggu jawaban pengguna
    /// (audit v1.2.46 browser M5): view menampilkannya sebagai
    /// alert; jawaban mengalir lewat `answer` di request, tepat
    /// satu kali, ke decisionHandler WebKit.
    @Published var pendingMediaPermission: MediaPermissionRequest?
    /// Dibaca coordinator: apakah host ini sudah diingat selalu
    /// diizinkan untuk jenis yang diminta (diisi view dari settings).
    var mediaPermissionGranted: ((String, Bool, Bool) -> Bool)?
    /// Dipanggil saat pengguna memilih "Selalu Izinkan" (diisi view,
    /// menulis ke settings + simpan).
    var onMediaPermissionRemember: ((String, Bool, Bool) -> Void)?
    /// True after the user fills from, or dismisses, the autofill offer
    /// for the current page: later `detected` reports (every focus into
    /// a login field re-fires one) must not bring the suggestion back.
    /// Reset on every committed navigation, so a genuinely new login
    /// page can offer again.
    var autofillSilenced: Bool = false
    var declinedSaveKeys: Set<String> = []
    @Published var consoleLogs: [UUID: [DevConsoleEntry]] = [:]
    @Published var networkLogs: [UUID: [DevNetworkEntry]] = [:]
    @Published var inspectedElement: DevElementInfo?
    @Published var isInspecting: Bool = false
    @Published var forensicRecording: Bool = false
    /// v1.2.52: jeda rekaman (R2-9), penghitung event terbuang karena cap,
    /// rule rekam-otomatis per host (item 9), sesi bernama (item 10).
    @Published var forensicPaused: Bool = false
    @Published var forensicDroppedCount: [String: Int] = [:]
    @Published var autoRecordRules: [AutoRecordRule] = []
    @Published var forensicSessions: [String: [ForensicSession]] = [:]
    /// Mode "rekam DRM saja" (item 36) — hanya event DRM + request yang
    /// berhubungan dengan DRM yang disimpan; hemat memori di sesi panjang.
    @Published var forensicDRMOnly: Bool = UserDefaults.standard.bool(forKey: "mjr-forensic-drm-only") {
        didSet { UserDefaults.standard.set(forensicDRMOnly, forKey: "mjr-forensic-drm-only") }
    }
    /// Forensic events, separated per website (keyed by host) — recordings
    /// from different sites never mix. v1.0.97.
    @Published var forensicEvents: [String: [ForensicEvent]] = [:]

    /// Item 20: halaman ini memakai DRM (ada event DRM yang terekam untuk host tab aktif).
    var pageUsesDRM: Bool {
        let host = URL(string: selectedTab?.urlString ?? "")?.host ?? "web"
        return (forensicEvents[host] ?? []).contains { $0.kind == .drm }
    }
    var forensicStartTime: Date?
    var forensicStorageBefore: (String, [String: String], [String: String])?
    @Published var forensicStorageDiff: [String] = []
    /// Intercept & breakpoint rules (v1.0.98) — persisted to
    /// mjr-intercept-rules.json; pushed to the page via applyInterceptRules().
    @Published var interceptRules: [InterceptRule] = []
    @Published var interceptEnabled = false
    /// The breakpoint currently waiting for the user's decision (nil when none).
    @Published var pendingBreakpoint: ForensicEvent?

    init() {
        reloadTabs()
    }

    /// Restores the saved tabs (URLs only, private tabs excluded) — run
    /// at launch.
    func reloadTabs() {
        // Restore the previous session: open tabs (URLs only, private
        // tabs excluded) survive the app being closed or swiped out of
        // the app switcher, and reload when the browser opens again.
        if let saved = Self.loadSavedTabs(), !saved.tabs.isEmpty {
            let restored: [BrowserTabState] = saved.tabs.map { s in
                var t = BrowserTabState()
                t.id = s.id
                t.title = s.title
                t.urlString = s.urlString
                t.groupID = s.groupID
                t.lastUsedAt = s.lastUsedAt
                if let url = URL(string: s.urlString), !s.urlString.isEmpty { t.pendingURL = url }
                return t
            }
            tabs = restored
            groups = saved.groups
            selectedID = saved.tabs.contains { $0.id == saved.selectedID } ? saved.selectedID : restored[0].id
        } else {
            let firstTab = BrowserTabState()
            tabs = [firstTab]
            selectedID = firstTab.id
        }
    }

    // MARK: Session persistence (open tabs survive app restarts)

    private static var tabsFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mjr-browser-tabs.json")
    }

    func saveTabs() {
        let saved = SavedBrowserSession(
            tabs: tabs.filter { !$0.isIncognito }.map {
                SavedBrowserTab(id: $0.id, title: $0.title, urlString: $0.urlString,
                                groupID: $0.groupID, lastUsedAt: $0.lastUsedAt)
            },
            groups: groups, selectedID: selectedID)
        if let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: Self.tabsFileURL, options: .atomic)
        }
    }

    private static func loadSavedTabs() -> SavedBrowserSession? {
        guard let data = try? Data(contentsOf: tabsFileURL),
              let saved = try? JSONDecoder().decode(SavedBrowserSession.self, from: data) else { return nil }
        return saved
    }

    var selectedTab: BrowserTabState? { tabs.first { $0.id == selectedID } }
    var selectedIndex: Int { max(0, tabs.firstIndex { $0.id == selectedID } ?? 0) }
    var normalTabs: [BrowserTabState] { tabs.filter { !$0.isIncognito } }
    var privateTabs: [BrowserTabState] { tabs.filter { $0.isIncognito } }
    var inactiveTabs: [BrowserTabState] {
        tabs.filter { $0.id != selectedID && Date().timeIntervalSince($0.lastUsedAt) > 21 * 24 * 3600 }
    }

    func select(_ id: UUID) {
        // Never select a tab that no longer exists (e.g. the overview's
        // close-last-tab flow calls onSelect after resetTab already
        // replaced the tab): selecting a dead id left the browser on a
        // blank screen instead of the fresh start page.
        guard tabs.contains(where: { $0.id == id }) else { return }
        selectedID = id
        detectedMedia = []
        touchTab(id)
        saveTabs()
    }

    func touchTab(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[idx].lastUsedAt = Date()
    }

    func newTab(url: URL? = nil, isIncognito: Bool = false) {
        var tab = BrowserTabState()
        tab.isIncognito = isIncognito
        if let url { tab.pendingURL = url; tab.urlString = url.absoluteString }
        tabs.append(tab)
        selectedID = tab.id
        saveTabs()
    }

    func closeTab(_ id: UUID) {
        // Closing the last remaining tab does not leave the user stuck:
        // the tab is reset to a fresh start page instead (same behaviour
        // as Chrome closing its last tab).
        if tabs.count == 1, tabs.first?.id == id {
            resetTab(id)
            return
        }
        guard tabs.count > 1 else { return }
        if let closing = tabs.first(where: { $0.id == id }), !closing.isIncognito, !closing.urlString.isEmpty {
            closedTabs.append(SavedBrowserTab(id: closing.id, title: closing.title, urlString: closing.urlString, groupID: closing.groupID, lastUsedAt: closing.lastUsedAt))
            if closedTabs.count > 10 { closedTabs.removeFirst(closedTabs.count - 10) }
        }
        let idx = tabs.firstIndex { $0.id == id } ?? 0
        tabs.removeAll { $0.id == id }
        for gi in groups.indices { groups[gi].tabIDs.removeAll { $0 == id } }
        thumbnails.removeValue(forKey: id)
        webViews[id]?.stopLoading()
        webViews.removeValue(forKey: id)
        loadingPending.removeValue(forKey: id)
        lastHistoryURL.removeValue(forKey: id)
        if selectedID == id { selectedID = tabs[max(0, idx - 1)].id }
        saveTabs()
    }

    /// Reopen the most recently closed tab (Cmd+Shift+T, v1.1.20 Fase 9).
    func reopenClosedTab() {
        guard let last = closedTabs.popLast(), !last.urlString.isEmpty, let url = URL(string: last.urlString) else { return }
        newTab(url: url)
    }

    /// Pindah ke tab browser berikutnya/sebelumnya (gestur geser pill,
    /// Cmd+Option+Panah di Catalyst). Melingkar: dari tab terakhir
    /// kembali ke pertama, dan sebaliknya — geser berulang tidak
    /// pernah mentok di ujung.
    func selectNextTab() {
        guard tabs.count > 1, let idx = tabs.firstIndex(where: { $0.id == selectedID }) else { return }
        selectedID = tabs[(idx + 1) % tabs.count].id
        saveTabs()
    }

    func selectPreviousTab() {
        guard tabs.count > 1, let idx = tabs.firstIndex(where: { $0.id == selectedID }) else { return }
        selectedID = tabs[(idx - 1 + tabs.count) % tabs.count].id
        saveTabs()
    }

    /// Replace a tab with a fresh start-page tab (new identity, so the old
    /// WKWebView — and its back/forward history — is discarded for a blank
    /// one). The private/normal mode of the tab is kept.
    func resetTab(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let incognito = tabs[idx].isIncognito
        webViews[id]?.stopLoading()
        webViews.removeValue(forKey: id)
        thumbnails.removeValue(forKey: id)
        loadingPending.removeValue(forKey: id)
        lastHistoryURL.removeValue(forKey: id)
        for gi in groups.indices { groups[gi].tabIDs.removeAll { $0 == id } }
        var fresh = BrowserTabState()
        fresh.isIncognito = incognito
        tabs[idx] = fresh
        selectedID = fresh.id
        saveTabs()
    }

    func navigateSelected(to url: URL) {
        guard let idx = tabs.firstIndex(where: { $0.id == selectedID }) else { return }
        tabs[idx].pendingURL = url
        tabs[idx].urlString = url.absoluteString
        tabs[idx].lastUsedAt = Date()
        // A fresh navigation supersedes any earlier failure of this tab.
        tabs[idx].loadErrorCode = nil
        tabs[idx].httpErrorCode = nil
        saveTabs()
    }

    func clearLoadError(for id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }), tabs[idx].loadErrorCode != nil else { return }
        tabs[idx].loadErrorCode = nil
    }

    /// The main-frame response carried an HTTP error status: show the
    /// app's own error page for it. A network failure and an HTTP
    /// error are mutually exclusive descriptions of one load, so the
    /// load-failure banner is cleared here.
    func setHTTPError(for id: UUID, status: Int) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[idx].httpErrorCode = status
        tabs[idx].loadErrorCode = nil
    }

    func clearHTTPError(for id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }), tabs[idx].httpErrorCode != nil else { return }
        tabs[idx].httpErrorCode = nil
    }

    /// Records a main-frame load failure for the tab, so the
    /// browser can say WHY the page did not open instead of showing
    /// a blank page with no explanation. Only the error code is
    /// kept; the view renders the wording in the app's language.
    /// The DNS wording is deliberately hedged: the app cannot prove
    /// a DNS filter blocked the host, only that the host could not
    /// be resolved or reached, which is also what a typo'd address
    /// or a genuinely dead server looks like.
    func recordLoadError(for id: UUID, error: Error) {
        let nsErr = error as NSError
        guard nsErr.domain == NSURLErrorDomain else { return }
        // Redirects and superseded loads cancel with -999; they are
        // not failures and must never surface as one.
        guard nsErr.code != NSURLErrorCancelled else { return }
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        // Only the tab's own host counts: a failed subframe (an ad or
        // tracker iframe) must not brand the whole page as broken.
        let tab = tabs[idx]
        let attemptedHost = bareHost(tab.pendingURL?.host ?? URL(string: tab.urlString)?.host)
        if let failing = failingURL(from: nsErr) {
            let failingHost = bareHost(failing.host)
            if let attemptedHost, let failingHost, attemptedHost != failingHost { return }
        }
        tabs[idx].loadErrorCode = nsErr.code
        tabs[idx].httpErrorCode = nil
    }

    private func bareHost(_ host: String?) -> String? {
        guard var h = host?.lowercased(), !h.isEmpty else { return nil }
        if h.hasPrefix("www.") { h = String(h.dropFirst(4)) }
        return h
    }

    private func failingURL(from nsErr: NSError) -> URL? {
        if let url = nsErr.userInfo[NSURLErrorFailingURLErrorKey] as? URL { return url }
        if let string = nsErr.userInfo[NSURLErrorFailingURLStringErrorKey] as? String { return URL(string: string) }
        return nil
    }

    /// A requested navigation has started (committed, finished or failed):
    /// the pending URL is in WebKit's hands now and must not be re-issued.
    func clearPending(for id: UUID) {
        loadingPending.removeValue(forKey: id)
        guard let idx = tabs.firstIndex(where: { $0.id == id }),
              tabs[idx].pendingURL != nil else { return }
        tabs[idx].pendingURL = nil
    }

    func recordHistoryIfNeeded(tabID: UUID, title: String, urlString: String) {
        guard let tab = tabs.first(where: { $0.id == tabID }), !tab.isIncognito,
              lastHistoryURL[tabID] != urlString else { return }
        lastHistoryURL[tabID] = urlString
        onHistoryRecord?(title, urlString)
    }

    func updateTab(id: UUID, title: String? = nil, urlString: String? = nil, progress: Double? = nil,
                   isLoading: Bool? = nil, canGoBack: Bool? = nil, canGoForward: Bool? = nil) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        if let title, !title.isEmpty { tabs[idx].title = title }
        if let urlString {
            tabs[idx].urlString = urlString
            tabs[idx].lastUsedAt = Date()
        }
        if let progress { tabs[idx].progress = progress }
        if let isLoading { tabs[idx].isLoading = isLoading }
        if let canGoBack { tabs[idx].canGoBack = canGoBack }
        if let canGoForward { tabs[idx].canGoForward = canGoForward }
        // A committed URL is the moment a tab becomes worth restoring.
        if urlString != nil { saveTabs() }
    }

    func goBack() { webViews[selectedID]?.goBack() }
    func goForward() { webViews[selectedID]?.goForward() }
    /// Back/forward history entries of the selected tab, for the
    /// long-press history menus (Safari/Chrome behaviour).
    func backListItems() -> [WKBackForwardListItem] { webViews[selectedID]?.backForwardList.backList ?? [] }
    func forwardListItems() -> [WKBackForwardListItem] { webViews[selectedID]?.backForwardList.forwardList ?? [] }
    func go(to item: WKBackForwardListItem) { webViews[selectedID]?.go(to: item) }
    func reload() {
        guard let webView = webViews[selectedID] else { return }
        // Dismiss the error sheet up front: the retry either loads
        // (didFinish keeps it cleared) or fails again (recordLoadError
        // re-shows it with the fresh code). Leaving it up hides the
        // loading state and makes Reload look dead.
        clearLoadError(for: selectedID)
        // A hung provisional navigation survives reload() untouched,
        // so a stuck page can only be fixed by killing the app or
        // closing the tab. Cancel the in-flight load first so the
        // retry starts from a clean slate, in place.
        webView.stopLoading()
        // After a provisional failure the web view never committed a
        // navigation, so reload() is a no-op and the error sheet just
        // sits there — the -1,005 report on Vidio. Re-issue the tab's
        // URL instead. A URL string that URL(string:) rejects
        // (spaces, unencoded characters) used to make this branch a
        // silent no-op too — retry percent-encoded before giving up.
        if webView.url != nil {
            webView.reload()
        } else if let tab = selectedTab, !tab.urlString.isEmpty,
                  let url = URL(string: tab.urlString)
                      ?? tab.urlString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:)) {
            webView.load(URLRequest(url: url))
        }
    }
    func hardReload() {
        guard let webView = webViews[selectedID] else { return }
        clearLoadError(for: selectedID)
        // Same hung-navigation reset as reload(): cancel first.
        webView.stopLoading()
        if webView.url != nil {
            webView.reloadFromOrigin()
        } else if let tab = selectedTab, !tab.urlString.isEmpty, let url = URL(string: tab.urlString) {
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60))
        }
    }
    func stop() { webViews[selectedID]?.stopLoading() }

    /// Highest lifted web-bar top per tab (CSS px, reported by the
    /// lift script), so the floating media/DevTools buttons hug the
    /// web navbar. Not persisted: the script re-reports on every page.
    /// Buttons clearance per tab (CSS px, computed by the lift script
    /// in the page's own coordinate system), so the floating
    /// media/DevTools buttons hug the web navbar. Not persisted: the
    /// script re-reports on every page.
    @Published private var liftedBarClearances: [UUID: CGFloat] = [:]

    /// Safari-style collapsing chrome (v1.1.6): true while the user is
    /// scrolling down a page — the bottom bar shrinks to a small
    /// host-only pill and the back/tab/menu buttons hide. Scrolling up
    /// (or reaching the top) expands it again. Driven by the web
    /// view's scroll delegate, not by JavaScript.
    @Published var chromeCollapsed = false
    /// While the address field is being edited the chrome must stay
    /// expanded; the view toggles this from isEditingAddress.
    var suppressChromeCollapse = false

    func clearLiftGeometry(for tabID: UUID) {
        liftedBarClearances.removeValue(forKey: tabID)
    }

    func onLiftGeometryMessage(tabID: UUID, body: [String: Any]) {
        if let n = body["clearance"] as? NSNumber {
            liftedBarClearances[tabID] = CGFloat(n.doubleValue)
        } else if let d = body["clearance"] as? Double {
            liftedBarClearances[tabID] = CGFloat(d)
        } else {
            // Explicit "no bar" report from the script: buttons hug
            // the pill (12pt). This is distinct from "no message
            // yet" (key absent -> 100pt safe default until the
            // script reports on a fresh document).
            liftedBarClearances[tabID] = 12
        }
    }

    /// Bottom clearance for the floating media/DevTools buttons: just
    /// above the lifted web navbar when one is up, the fixed 100pt
    /// above the pill when the page has no navbar.
    func floatingButtonsClearance() -> CGFloat {
        max(12, liftedBarClearances[selectedID] ?? 100)
    }

    // MARK: Per-site zoom + print

    /// Set before a zoom-only settings mutation so the settings-change
    /// handler applies the zoom live instead of reloading the page.
    var skipNextReload = false

    /// Zoom scale for a host: exact clean-host entry wins, then the
    /// www-insensitive / subdomain match used by the other per-site lists.
    func zoomScale(for host: String) -> Double {
        let clean = BrowserSession.cleanHostEntry(host)
        if let exact = latestSettings.siteZoom[clean] { return exact }
        func bare(_ s: String) -> String {
            var h = BrowserSession.cleanHostEntry(s)
            if h.hasPrefix("www.") { h = String(h.dropFirst(4)) }
            return h
        }
        let h = bare(host)
        for (key, scale) in latestSettings.siteZoom {
            let b = bare(key)
            if h == b || h.hasSuffix("." + b) { return scale }
        }
        return 1.0
    }

    /// Sends the current chrome height to the bottom-bar lift script, so
    /// a site's own fixed/sticky bottom nav sits above the floating
    /// address pill. Re-applied on every finished navigation (didFinish)
    /// and whenever the inset changes (applyScrollInsets), since a new
    /// document starts with no lift value.
    /// Nilai lift terakhir yang didorong ke tiap webView (v1.2.35):
    /// dorongan yang sama persis tidak boleh dievaluasi ulang —
    /// applyScrollInsets dan refreshChromeOverlap bisa terpanggil
    /// tiap frame animasi chrome, dan tiap evaluateJavaScript yang
    /// berulang membebani proses web tepat saat halaman di-scroll.
    /// Kunci ObjectIdentifier webView; entri mengikuti umur tab
    /// (webView per tab dipertahankan session selama tab hidup).
    private var lastLiftPush: [ObjectIdentifier: (pill: CGFloat, lift: CGFloat)] = [:]

    /// DevTools body collection flag (audit v1.2.46 M2): the in-page
    /// bridge only clones response bodies while the DevTools panel is
    /// open. A fresh document resets window properties, so the flag
    /// is re-planted on every navigation finish/commit.
    var devToolsCollect = false

    func pushDevToolsCollect(to webView: WKWebView) {
        webView.evaluateJavaScript("window.__mjrDevToolsCollect = \(devToolsCollect ? "true" : "false");", completionHandler: nil)
    }

    func pushDevToolsCollectToSelected() {
        if let webView = webViews[selectedID] { pushDevToolsCollect(to: webView) }
    }

    func pushBottomBarLift(to webView: WKWebView, force: Bool = false) {
        #if targetEnvironment(macCatalyst)
        // Mac (Catalyst) tidak punya pil mengambang: lift harus 0.
        // Tanpa gate ini, default chromeLiftPx = 120 yang tidak
        // pernah diukur di Mac ditanam ke setiap halaman (audit
        // v1.2.46 browser M1). Script-nya sendiri default 0.
        webView.evaluateJavaScript("window.__mjrPillTop = 0; window.__mjrChromeBottom = 0;", completionHandler: nil)
        return
        #endif
        // Plant the value as a plain var FIRST: if the lift script is
        // not installed yet, the guarded setter call below is a
        // no-op and the value would otherwise be lost — the script
        // reads window.__mjrChromeBottom on every pass, so planting
        // it makes any later install pick the measured height up
        // instead of defaulting to 0 and lifting nothing (YouTube
        // report 2 Dec 2026: navbar left behind the pill on 1.0.50).
        // v1.2.35: jangan dorong ulang nilai yang sama (<=0,5pt dari
        // dorongan terakhir ke webView ini) — pemanggil fungsi ini
        // (applyScrollInsets, refreshChromeOverlap) bisa jalan tiap
        // frame animasi chrome, dan evaluateJavaScript berulang
        // membebani proses web saat halaman sedang di-scroll.
        // force dipakai dorongan kedua installBottomBarLift, supaya
        // setter __mjrSetChromeBottom tetap terpanggil sesudah script
        // terpasang seperti semula.
        if !force {
            let key = ObjectIdentifier(webView)
            if let last = lastLiftPush[key], abs(last.pill - pillTopPx) <= 0.5, abs(last.lift - chromeLiftPx) <= 0.5 { return }
            lastLiftPush[key] = (pillTopPx, chromeLiftPx)
        }
        webView.evaluateJavaScript("window.__mjrPillTop = \(pillTopPx); window.__mjrChromeBottom = \(chromeLiftPx); window.__mjrSetChromeBottom && window.__mjrSetChromeBottom(\(chromeLiftPx));", completionHandler: nil)
    }

    /// Injects the bottom-bar lift script into a live document (the
    /// script guards against double-install) and pushes the current
    /// chrome height. User scripts only run at document load, so a tab
    /// whose document predates the build that added the script would
    /// never get the lift until a reload — this heals that on tab
    /// attach and on finished navigation.
    func installBottomBarLift(to webView: WKWebView) {
        #if targetEnvironment(macCatalyst)
        pushBottomBarLift(to: webView)
        return
        #endif
        pushBottomBarLift(to: webView)
        webView.evaluateJavaScript(BrowserSession.bottomBarLiftScript, completionHandler: nil)
        pushBottomBarLift(to: webView, force: true)
    }

    /// Injects the pinch-zoom viewport fix into a live document (the
    /// script guards against double-install). User scripts registered
    /// during didCommit do not reliably run in the committing
    /// document, so this direct evaluation is what unlocks finger
    /// zoom on the first load; the registered user script covers
    /// later navigations.
    func installPinchZoom(to webView: WKWebView) {
        webView.evaluateJavaScript(BrowserSession.pinchZoomScript, completionHandler: nil)
    }

    /// Applies the host's zoom with the CSS `zoom` property WebKit honours.
    /// Re-applied on every finished navigation (didFinish), since a new
    /// document starts at 100%. Clearing the property restores 100%.
    func applyZoom(to webView: WKWebView) {
        guard let host = webView.url?.host, !host.isEmpty else { return }
        let scale = zoomScale(for: host)
        if scale == 1.0 {
            webView.evaluateJavaScript("if(document.body){document.body.style.zoom='';}", completionHandler: nil)
        } else {
            webView.evaluateJavaScript("if(document.body){document.body.style.zoom='\(scale)';}", completionHandler: nil)
        }
    }

    func applyZoomToCurrent() {
        if let webView = webViews[selectedID] { applyZoom(to: webView) }
    }

    /// Prints the current page with the system print sheet (AirPrint /
    /// Save as PDF). WKWebView's own print formatter paginates the page.
    func printCurrentPage() {
        guard let webView = webViews[selectedID] else { return }
        let controller = UIPrintInteractionController.shared
        controller.printFormatter = webView.viewPrintFormatter()
        if UIDevice.current.userInterfaceIdiom == .pad {
            controller.present(from: webView.bounds, in: webView, animated: true, completionHandler: nil)
        } else {
            controller.present(animated: true, completionHandler: nil)
        }
    }

    // MARK: Groups

    @discardableResult
    func createGroup(name: String, colorHex: Int, tabIDs: [UUID] = []) -> BrowserTabGroup {
        let group = BrowserTabGroup(name: name, colorHex: colorHex, tabIDs: tabIDs)
        groups.append(group)
        for tabID in tabIDs { setTabGroup(tabID, groupID: group.id) }
        saveTabs()
        return group
    }

    /// Creates a fresh tab already inside a group (used by the group
    /// detail "Tambah tab" sheet): a blank tab when no URL is given,
    /// so the user can type a new address in the address bar, or a
    /// tab loading the given URL. Returns the new tab's id.
    @discardableResult
    func newTabInGroup(url: URL? = nil, groupID: UUID) -> UUID {
        newTab(url: url)
        let id = selectedID
        setTabGroup(id, groupID: groupID)
        return id
    }

    func setTabGroup(_ tabID: UUID, groupID: UUID?) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let old = tabs[idx].groupID
        tabs[idx].groupID = groupID
        if let old, let gi = groups.firstIndex(where: { $0.id == old }) {
            groups[gi].tabIDs.removeAll { $0 == tabID }
        }
        if let groupID, let gi = groups.firstIndex(where: { $0.id == groupID }),
           !groups[gi].tabIDs.contains(tabID) {
            groups[gi].tabIDs.append(tabID)
        }
        saveTabs()
    }

    /// Drag-and-drop grouping: dropping one tab onto another merges
    /// them into a group folder — the dragged tab joins the target's
    /// group, the target joins the dragged tab's group, or a new group
    /// is created holding both. Dropping a tab onto itself is a no-op.
    func mergeTabsIntoGroup(draggedID: UUID, targetID: UUID) {
        guard draggedID != targetID else { return }
        guard let target = tabs.first(where: { $0.id == targetID }),
              tabs.contains(where: { $0.id == draggedID }) else { return }
        if let gid = target.groupID {
            setTabGroup(draggedID, groupID: gid)
        } else if let dragged = tabs.first(where: { $0.id == draggedID }), let gid = dragged.groupID {
            setTabGroup(targetID, groupID: gid)
        } else {
            _ = createGroup(
                name: "Grup baru",
                colorHex: BrowserTabGroup.presetColors.randomElement() ?? 0x34C759,
                tabIDs: [targetID, draggedID])
        }
    }

    func deleteGroup(_ id: UUID) {
        for idx in tabs.indices where tabs[idx].groupID == id { tabs[idx].groupID = nil }
        groups.removeAll { $0.id == id }
        saveTabs()
    }

    func renameGroup(_ id: UUID, name: String, colorHex: Int) {
        guard let gi = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[gi].name = name
        groups[gi].colorHex = colorHex
    }

    func tabs(in group: BrowserTabGroup) -> [BrowserTabState] {
        group.tabIDs.compactMap { id in tabs.first { $0.id == id } }
    }

    func group(of tab: BrowserTabState) -> BrowserTabGroup? {
        guard let gid = tab.groupID else { return nil }
        return groups.first { $0.id == gid }
    }

    // MARK: Thumbnails & page text

    func captureThumbnail(for id: UUID) {
        guard let webView = webViews[id] else { return }
        webView.takeSnapshot(with: nil) { [weak self] image, _ in
            guard let image else { return }
            DispatchQueue.main.async { self?.thumbnails[id] = image }
        }
    }

    func captureAllThumbnails() {
        for id in webViews.keys { captureThumbnail(for: id) }
    }

    func extractPageText(completion: @escaping (String) -> Void) {
        guard let webView = webViews[selectedID] else { completion(""); return }
        webView.evaluateJavaScript("document.body ? document.body.innerText : ''") { result, _ in
            completion((result as? String) ?? "")
        }
    }

    /// Last compiled content-rule lists, kept so compatibility mode can
    /// re-apply them when a tab leaves a compat host without recompiling.
    private var compiledLists: [WKContentRuleList] = []

    /// Applies content rules + user scripts. Rule compilation runs on a
    /// background queue, so the new bundle is registered asynchronously;
    /// callers that must act only after registration (e.g. reloading the
    /// page so the new scripts run in the fresh document) pass
    /// `completion`, which runs on the main queue after configureContent.
    func applyRulesAndScripts(settings: BrowserSettings, completion: (() -> Void)? = nil) {
        latestSettings = settings
        AdBlockRules.compile(settings: settings) { [weak self] lists in
            AdBlockRules.compileExtensionRules(settings: settings) { [weak self] extLists in
                guard let self else { return }
                let allLists = lists + extLists
                DispatchQueue.main.async {
                    self.compiledLists = allLists
                    self.blockedStatus = allLists.isEmpty ? "AdBlock: off (no rules)" : "AdBlock: on"
                    for (_, webView) in self.webViews {
                        self.configureContent(for: webView, settings: settings, lists: allLists)
                    }
                    completion?()
                }
            }
        }
    }

    /// Compatibility hosts (e.g. DRM video sites): content rules and
    /// injected scripts are stripped for these pages, because blockers
    /// and page scripts can break license/key requests and player code.
    func isCompatHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        return latestSettings.drmCompatHosts.contains { h in
            let h = h.lowercased()
            return host == h || host.hasSuffix("." + h)
        }
    }

    /// (Re)applies content rules + user scripts to one web view, honouring
    /// compatibility mode for its current host. Called after every
    /// navigation commit, so leaving a compat host restores blocking.
    func refreshCompatibility(for webView: WKWebView) {
        configureContent(for: webView, settings: latestSettings, lists: compiledLists)
    }

    func configureContent(for webView: WKWebView, settings: BrowserSettings, lists: [WKContentRuleList]) {
        let ucc = webView.configuration.userContentController
        ucc.removeAllContentRuleLists()
        ucc.removeAllUserScripts()
        // DevTools bridge: always present so console / fetch / XHR
        // activity can be shown in the F12 panel.
        ucc.addUserScript(WKUserScript(
            source: DevToolsBridge.script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true))
        // Forensics hook: always present so recording can start at any
        // moment; it only logs while the user has recording on.
        ucc.addUserScript(WKUserScript(
            source: WebForensics.hookScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true))
        // Login capture: always present (even on compat hosts) so
        // save prompts and autofill keep working there.
        ucc.addUserScript(WKUserScript(
            source: PasswordStore.detectionScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true))
        // Bottom-bar lift: always present so a site's own bottom nav is
        // never hidden behind the floating address pill.
        ucc.addUserScript(WKUserScript(
            source: BrowserSession.bottomBarLiftScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true))
        // Pinch-to-zoom: always present so two-finger zoom works on
        // every site, including pages whose viewport meta forbids
        // scaling (user-scalable=no). The script only drops the
        // scale locks; the layout at load is unchanged.
        ucc.addUserScript(WKUserScript(
            source: BrowserSession.pinchZoomScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true))
        // Block stats: always present so failed tracker/ad loads are
        // counted on every page; the native side only records loads
        // matching MJR Browser's tracker/ad host lists, and only while
        // AdBlock is on.
        ucc.addUserScript(WKUserScript(
            source: BlockStats.script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true))
        // Live media sniffer (UltimateBrowser port): hooks the page's
        // fetch/XHR and re-scans the resource buffer every few seconds
        // so media the player fetches after load — notably YouTube
        // videoplayback URLs — is reported live instead of only on
        // scan. Gated on the same switch as the scheduled scans.
        if settings.mediaDetectionEnabled {
            ucc.addUserScript(WKUserScript(
                source: MediaDetector.liveSnifferScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        }
        // Web cleanup + Terabox "play in app" bypass: present on
        // every page. The cleanup layer (ads, recommendations, app
        // nags, promo popups) runs on every site; the Terabox inline
        // player is self-gated on the hostname inside the script, so
        // it only acts on Terabox share pages.
        ucc.addUserScript(WKUserScript(
            source: BrowserSession.teraboxAppBypassScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true))
        // Google AI Overview pill: self-gated on the hostname
        // inside the script, so it is present on every page but
        // only acts on Google search results.
        ucc.addUserScript(WKUserScript(
            source: BrowserSession.googleAIOverviewScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true))
        let compat = isCompatHost(webView.url?.host)
        if !compat {
            for list in lists { ucc.add(list) }
            // AdBlock on: remove AdSense/vignette leftovers content
            // rules cannot collapse (SnapSave empty ADVERTISEMENT box
            // + full-screen vignette). Gated on adBlockEnabled via the
            // compiled lists: dynamicRules only emits the ad blocks
            // when it is on, and applyRulesAndScripts recompiles on
            // toggle, so this script follows the same switch.
            if settings.adBlockEnabled {
                ucc.addUserScript(WKUserScript(
                    source: BrowserSession.adOverlayRemoverScript,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true))
            }
                    // WebExtension shim: injected once, before any
                    // imported content script that uses chrome/browser.
                    if settings.extensions.contains(where: { $0.enabled && $0.imported && $0.runs(on: webView.url) }) {
                        ucc.addUserScript(WKUserScript(
                            source: WebExtensionShim.script,
                            injectionTime: .atDocumentStart,
                            forMainFrameOnly: true))
                    }
                    for ext in settings.extensions where ext.enabled && ext.runs(on: webView.url) {
                        ucc.addUserScript(WKUserScript(
                            source: ext.guardedSource,
                            injectionTime: ext.atDocumentStart ? .atDocumentStart : .atDocumentEnd,
                            forMainFrameOnly: true))
                    }
                    // Background playback: keep the page "visible" so players
                    // do not pause themselves when the app backgrounds.
                    if settings.backgroundPlayback {
                        ucc.addUserScript(WKUserScript(
                            source: BrowserSession.backgroundPlaybackScript,
                            injectionTime: .atDocumentStart,
                            forMainFrameOnly: true))
                    }
                    // In-page PiP button: only a real tap on the page is
                    // accepted by WebKit as the gesture for entering PiP.
                    if settings.pictureInPicture {
                        ucc.addUserScript(WKUserScript(
                            source: BrowserSession.pipButtonScript,
                            injectionTime: .atDocumentEnd,
                            forMainFrameOnly: true))
                    }
                    // Address detection: linkify street addresses to Google
                    // Maps (route + local info) when enabled.
                    if settings.detectAddresses {
                        ucc.addUserScript(WKUserScript(
                            source: BrowserSession.addressDetectorScript,
                            injectionTime: .atDocumentEnd,
                            forMainFrameOnly: true))
                    }
                    // Timer bypass: speed up countdown waits (download
                    // pages, link shorteners) when enabled.
                    if settings.skipTimers {
                        ucc.addUserScript(WKUserScript(
                            source: BrowserSession.timerBypassScript(mode: settings.timerBypassMode, autoGetLink: settings.autoClickGetLink),
                            injectionTime: .atDocumentStart,
                            forMainFrameOnly: true))
                    }
                    // Freeze timers on the listed hosts only.
                    if !settings.freezeTimerHosts.isEmpty {
                        ucc.addUserScript(WKUserScript(
                            source: BrowserSession.timerFreezeScript(hosts: settings.freezeTimerHosts),
                            injectionTime: .atDocumentStart,
                            forMainFrameOnly: true))
                    }
                    // No-redirect mode: download clicks go straight to the
                    // final link, cross-host popups are dropped.
                    if settings.noRedirects {
                        ucc.addUserScript(WKUserScript(
                            source: BrowserSession.redirectBlockScript,
                            injectionTime: .atDocumentStart,
                            forMainFrameOnly: true))
                    }
                    }
                    webView.allowsLinkPreview = settings.linkPreview
                    if #available(iOS 16.4, *) { webView.isInspectable = settings.webInspector }
                    // Compatibility pages always use the default (mobile
                    // Safari) user agent: a desktop UA can make a video
                    // site serve Widevine instead of FairPlay, which iOS
                    // cannot play at all. Otherwise the Site configuration
                    // for this host wins (desktop mode, then its own
                    // user-agent choice), then the global preset.
                    let pageHost = webView.url?.host
                    if compat {
                        webView.customUserAgent = nil
                    } else if let pageHost, settings.isSiteDesktopMode(for: pageHost) {
                        webView.customUserAgent = UserAgentPreset.mac.uaString
                    } else if let pageHost, let preset = settings.siteUAOverride(for: pageHost) {
                        webView.customUserAgent = preset.uaString
                    } else {
                        webView.customUserAgent = settings.effectiveUserAgent
                    }
                    // Per-site JavaScript switch (Site configuration). The
                    // preference sticks to this tab's web view, so leaving
                    // the host restores the default on the next commit.
                    if let pageHost {
                        webView.configuration.preferences.javaScriptEnabled = !settings.isSiteJavaScriptBlocked(for: pageHost)
                    }
    }

    /// Manual "find media" (⋯ menu): scans the live page for
    /// video/image/audio, including blob: sources and lazy-loaded
    /// feed media, and reports through onMediaFound.
    func findMedia() {
        let tabID = selectedID
        let baseURL = selectedTab.flatMap { URL(string: $0.urlString) }
        evaluateJS(MediaDetector.scanScript) { [weak self] result, _ in
            guard let self else { return }
            let found = MediaDetector.parse(result, baseURL: baseURL)
            DispatchQueue.main.async {
                guard self.selectedID == tabID else { return }
                self.detectedMedia = found
                self.onMediaFound?(found)
                self.scanMediaDeep(tabID: tabID, baseURL: baseURL)
            }
        }
    }

    // MARK: - Download website source (one page, offline copy)

    /// The downloader for the in-progress (or last) source download, shown
    /// by the SourceDownloadSheet. Set before the page scan runs, so the
    /// sheet can show the collecting state.
    @Published var sourceDownload: WebSourceDownloader?

    /// Fired (on the main thread) when a source download starts, so the
    /// view can present its sheet — the same shape as onMediaFound.
    var onSourceDownloadStarted: (() -> Void)?

    /// Scans the selected tab for its source files (live DOM + scripts,
    /// stylesheets, images, fonts) and downloads them as an offline copy
    /// with a ZIP in Downloads. Video/audio are skipped by design.
    /// Download every image on the page (with page cookies) into one ZIP
    /// in Downloads (v1.0.99, power item 5).
    func downloadAllImages(completion: @escaping (String) -> Void) {
        let collect = "(function(){ var urls=[]; document.querySelectorAll('img').forEach(function(i){ if(i.currentSrc) urls.push(i.currentSrc); }); return JSON.stringify(urls); })();"
        evaluateJS(collect) { [weak self] result, _ in
            guard let self, let json = result as? String, let data = json.data(using: .utf8),
                  let raw = try? JSONSerialization.jsonObject(with: data) as? [String] else {
                DispatchQueue.main.async { completion("Tidak ada gambar ditemukan.") }
                return
            }
            let urls = raw.compactMap { URL(string: $0) }.filter { $0.scheme?.hasPrefix("http") == true }
            guard !urls.isEmpty else {
                DispatchQueue.main.async { completion("Tidak ada gambar ditemukan.") }
                return
            }
            let webView = self.webViews[self.selectedID]
            webView?.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                Task.detached {
                    let fm = FileManager.default
                    let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
                    let urlSession = URLSession(configuration: .default)
                    var saved = 0
                    for (i, url) in urls.prefix(200).enumerated() {
                        var req = URLRequest(url: url, timeoutInterval: 30)
                        let matching = cookies.filter { c in
                            guard let host = url.host else { return false }
                            return host == c.domain || host.hasSuffix(c.domain) || c.domain.hasSuffix(host)
                        }
                        if !matching.isEmpty {
                            req.setValue(matching.map { $0.name + "=" + $0.value }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
                        }
                        guard let (data, resp) = try? await urlSession.data(for: req),
                              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else { continue }
                        let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension
                        let name = "gambar-" + String(format: "%03d", i + 1) + "." + ext
                        try? data.write(to: tmp.appendingPathComponent(name))
                        saved += 1
                    }
                    guard saved > 0 else {
                        DispatchQueue.main.async { completion("Gagal mengunduh gambar.") }
                        return
                    }
                    let f = DateFormatter()
                    f.dateFormat = "yyyyMMdd-HHmm"
                    let dir = DownloadStore.downloadsDirectory()
                    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    let zipURL = dir.appendingPathComponent("Gambar-" + f.string(from: Date()) + ".zip")
                    do {
                        try? fm.removeItem(at: zipURL)
                        let archive = try Archive(url: zipURL, accessMode: .create)
                        let files = try fm.subpathsOfDirectory(atPath: tmp.path)
                        for rel in files.sorted() {
                            let fileURL = tmp.appendingPathComponent(rel)
                            try archive.addEntry(with: rel, fileURL: fileURL, compressionMethod: .deflate)
                        }
                        try? fm.removeItem(at: tmp)
                        let msg = "Tersimpan: " + zipURL.lastPathComponent + " (" + String(saved) + " gambar)"
                        DispatchQueue.main.async { completion(msg) }
                    } catch {
                        DispatchQueue.main.async { completion("Gagal membuat ZIP: " + error.localizedDescription) }
                    }
                }
            }
        }
    }

    func startSourceDownload() {
        let tabID = selectedID
        guard let pageURL = selectedTab.flatMap({ URL(string: $0.urlString) }),
              let webView = webViews[selectedID] else { return }
        let downloader = WebSourceDownloader(pageURL: pageURL)
        sourceDownload = downloader
        onSourceDownloadStarted?()
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self else { return }
            self.evaluateJS(WebSourceDownloader.collectScript) { [weak self] result, _ in
                guard let self else { return }
                guard self.selectedID == tabID else { return }
                guard let collection = WebSourceDownloader.parse(result, baseURL: pageURL) else {
                    downloader.fail("Tidak bisa membaca halaman ini.")
                    return
                }
                downloader.start(from: collection, cookies: cookies)
            }
        }
    }

    // MARK: DevTools logging

    func recordNavigation(tabID: UUID, url: URL, status: Int, responseHeaders: [String: String] = [:]) {
        let entry = DevNetworkEntry(method: "NAV", url: url.absoluteString, status: status, durationMs: 0, source: "navigation", responseHeaders: responseHeaders)
        networkLogs[tabID, default: []].append(entry)
        trimNetworkLog(tabID)
    }

    func appendConsole(tabID: UUID, level: String, text: String) {
        consoleLogs[tabID, default: []].append(DevConsoleEntry(level: level, text: text))
        if consoleLogs[tabID]?.count ?? 0 > 300 {
            consoleLogs[tabID]?.removeFirst((consoleLogs[tabID]?.count ?? 0) - 300)
        }
    }

    func appendNetwork(tabID: UUID, entry: DevNetworkEntry) {
        networkLogs[tabID, default: []].append(entry)
        trimNetworkLog(tabID)
    }

    private func trimNetworkLog(_ tabID: UUID) {
        if networkLogs[tabID]?.count ?? 0 > 300 {
            networkLogs[tabID]?.removeFirst((networkLogs[tabID]?.count ?? 0) - 300)
        }
    }

    func evaluateJS(_ script: String, completion: ((Any?, Error?) -> Void)? = nil) {
        guard let webView = webViews[selectedID] else { completion?(nil, nil); return }
        webView.evaluateJavaScript(script, completionHandler: completion)
    }

    // MARK: - In-page media detection (Instagram, Facebook, X, TikTok…)

    /// Media found by the last scan of the selected tab. Empty until
    /// the first scan after a navigation finishes.
    @Published var detectedMedia: [GrabbedMedia] = []

    /// Best audio URL captured live on the selected tab (by itag
    /// rank), paired onto YouTube video rows that arrive without one.
    /// Reset by every fresh scan.
    private var liveBestAudioURL: String?
    private var liveBestAudioRank: Int = .max
    /// Last tab+video key extraction ran for (YouTubeKit). Reset on
    /// every navigation so a reload re-extracts.
    private var extractedYouTubeKey: String?
    /// Blob-fetch progress per media id (0...1), for the sheet's rows.
    @Published var blobProgress: [String: Double] = [:]
    private var mediaScanGeneration = 0
    private var blobFetches: [String: BlobFetchState] = [:]
    private var dashFetches: [String: DashFetchState] = [:]

    /// One in-flight DASH manifest fetch, delivered from the page
    /// through the mjrDashManifest message handler (audit M7).
    private final class DashFetchState {
        var continuation: CheckedContinuation<[MediaDetector.DashRepresentation], Never>?
        var finished = false
        let lock = NSLock()
        init(continuation: CheckedContinuation<[MediaDetector.DashRepresentation], Never>) {
            self.continuation = continuation
        }
        func resume(with reps: [MediaDetector.DashRepresentation]) {
            lock.lock()
            guard !finished, let cont = continuation else { lock.unlock(); return }
            finished = true
            continuation = nil
            lock.unlock()
            cont.resume(returning: reps)
        }
    }

    /// One parsed DASH manifest, posted from the page through the
    /// mjrDashManifest handler.
    func onDashManifestMessage(_ body: [String: Any]) {
        guard let id = body["id"] as? String, let state = dashFetches[id] else { return }
        dashFetches[id] = nil
        state.resume(with: MediaDetector.parseManifest(body["result"]))
    }

    /// One in-flight blob: fetch, chunked from the page through the
    /// mjrMediaBlob message handler.
    private final class BlobFetchState {
        var chunks: [Int: Data] = [:]
        var expectedTotal = 0
        var error: String?
        var continuation: CheckedContinuation<Data?, Never>?
        var finished = false
        let lock = NSLock()
        func assembledData() -> Data? {
            guard error == nil, expectedTotal > 0, chunks.count == expectedTotal else { return nil }
            var data = Data()
            for i in 0..<expectedTotal {
                guard let chunk = chunks[i] else { return nil }
                data.append(chunk)
            }
            return data
        }
        func tryFinish() {
            lock.lock()
            guard !finished, let cont = continuation else { lock.unlock(); return }
            let data = assembledData()
            guard error != nil || data != nil else { lock.unlock(); return }
            finished = true
            lock.unlock()
            cont.resume(returning: data)
        }
        func finishNil() {
            lock.lock()
            guard !finished, let cont = continuation else { lock.unlock(); return }
            finished = true
            lock.unlock()
            cont.resume(returning: nil)
        }
    }

    /// Runs the DOM scan on the selected tab and adopts the result
    /// only if the user is still on the same tab.
    func scanMedia() {
        let tabID = selectedID
        let baseURL = selectedTab.flatMap { URL(string: $0.urlString) }
        evaluateJS(MediaDetector.scanScript) { [weak self] result, _ in
            guard let self else { return }
            let found = MediaDetector.parse(result, baseURL: baseURL)
            DispatchQueue.main.async {
                if self.selectedID == tabID {
                    self.liveBestAudioURL = nil
                    self.liveBestAudioRank = .max
                    // YouTube rows merged by an earlier extraction must
                    // survive a rescan: replacing detectedMedia would
                    // wipe them, and the once-per-tab+video guard would
                    // block re-extraction, leaving generic rows only
                    // until the next navigation (the .188 symptom:
                    // extract rows=7 logged, nothing in the sheet).
                    // Preserve them only for the same video — a
                    // different video drops the old rows and the guard
                    // lets the new video's extraction run.
                    var keep: [GrabbedMedia] = []
                    if let baseURL, let vid = YouTubeExtraction.videoID(from: baseURL),
                       self.extractedYouTubeKey == "\(tabID.uuidString):\(vid)" {
                        let seen = Set(found.map(\.url))
                        keep = self.detectedMedia.filter {
                            !seen.contains($0.url)
                                && ($0.kind == .youtube
                                    || ($0.kind == .audio && URL(string: $0.url)?.host?.hasSuffix("googlevideo.com") == true))
                        }
                    }
                    self.detectedMedia = found + keep
                    self.scanMediaDeep(tabID: tabID, baseURL: baseURL)
                }
            }
        }
    }

    /// Deep-scan follow-up: re-fetches the page's fetch/XHR responses
    /// and MERGES any extra media into detectedMedia, never replacing
    /// it. The synchronous scan's results stay visible even if this
    /// is slow or fails — merging one async script into the scan is
    /// what broke Facebook detection after v0.6.132.
    func scanMediaDeep(tabID: UUID, baseURL: URL?) {
        extractYouTubeFormats(tabID: tabID, baseURL: baseURL)
        evaluateJS(MediaDetector.deepScanScript) { [weak self] result, _ in
            guard let self else { return }
            let extra = MediaDetector.parse(result, baseURL: baseURL)
            guard !extra.isEmpty else { return }
            DispatchQueue.main.async {
                guard self.selectedID == tabID else { return }
                var merged = self.detectedMedia
                var seen = Set(merged.map(\.url))
                for item in extra where !seen.contains(item.url) {
                    seen.insert(item.url)
                    merged.append(item)
                }
                self.detectedMedia = Array(merged.prefix(50))
            }
        }
    }

    /// YouTubeKit extraction for the selected tab's watch page: runs
    /// once per tab+video (guarded by extractedYouTubeKey) and merges
    /// deciphered stream rows alongside the scan/sniffer rows.
    func extractYouTubeFormats(tabID: UUID, baseURL: URL?) {
        guard latestSettings.mediaDetectionEnabled, let baseURL else { return }
        guard let videoID = YouTubeExtraction.videoID(from: baseURL) else {
            let host = (baseURL.host ?? "").lowercased()
            if host.hasSuffix("youtube.com") || host == "youtu.be" {
                MJRLog("[YT] no videoID host=\(host)")
            }
            return
        }
        let key = "\(tabID.uuidString):\(videoID)"
        guard extractedYouTubeKey != key else { return }
        extractedYouTubeKey = key
        MJRLog("[YT] extract start videoID=\(videoID)")
        Task {
            let rows = await YouTubeExtraction.formats(for: videoID)
            guard !rows.isEmpty else {
                // A failed attempt must NOT poison the tab: the key is
                // cleared so the next scan/rescan retries instead of
                // skipping this video forever (the .184 sheet showed
                // generic rows only, with rescan unable to recover).
                MJRLog("[YT] extract empty videoID=\(videoID) retry-on-next-scan")
                DispatchQueue.main.async { [weak self] in self?.extractedYouTubeKey = nil }
                return
            }
            MJRLog("[YT] extract rows=\(rows.count) videoID=\(videoID)")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.selectedID == tabID else { return }
                for row in rows { self.mergeLiveMedia(row) }
            }
        }
    }

    /// Called on didFinish: clears stale results, then scans twice
    /// (1.5s and 4.5s) so lazily rendered feeds (Instagram/Facebook)
    /// have time to mount their media. A newer navigation cancels
    /// older generations.
    func scheduleMediaScan() {
        mediaScanGeneration += 1
        let generation = mediaScanGeneration
        let tabID = selectedID
        detectedMedia = []
        extractedYouTubeKey = nil
        guard latestSettings.mediaDetectionEnabled else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard generation == mediaScanGeneration, tabID == selectedID else { return }
            scanMedia()
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard generation == mediaScanGeneration, tabID == selectedID else { return }
            scanMedia()
        }
    }

    /// Parses a DASH manifest in-page and returns its direct media
    /// URLs (see MediaDetector.dashManifestScript). Empty when the
    /// manifest has no BaseURL entries or the fetch failed/timed out.
    func fetchDashRepresentations(_ media: GrabbedMedia) async -> [MediaDetector.DashRepresentation] {
        let id = UUID().uuidString
        return await withCheckedContinuation { (cont: CheckedContinuation<[MediaDetector.DashRepresentation], Never>) in
            let state = DashFetchState(continuation: cont)
            dashFetches[id] = state
            evaluateJS(MediaDetector.dashManifestScript(url: media.url, id: id))
            // 15s timeout, sama seperti XHR lama: tanpa pesan balasan
            // (halaman ditutup, handler belum terpasang), pemanggil
            // tidak boleh menggantung.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                dashFetches[id] = nil
                state.resume(with: [])
            }
        }
    }

    /// Streams a blob: URL's bytes out of the page. Returns nil on
    /// error, oversize (>200 MB) or a 12s stall. A fast, explicit
    /// nil (instead of a 120s hang) lets the caller move on to the
    /// next download path instead of spinning the sheet.
    func fetchBlobMedia(_ media: GrabbedMedia) async -> Data? {
        let id = media.id.uuidString
        let state = BlobFetchState()
        blobFetches[id] = state
        defer { blobFetches[id] = nil }
        let started = Date()
        evaluateJS(MediaDetector.blobFetchScript(url: media.url, id: id))
        let result: Data? = await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            state.lock.lock()
            state.continuation = cont
            state.lock.unlock()
            state.tryFinish()
            Task {
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                state.finishNil()
            }
        }
        let elapsed = Int(Date().timeIntervalSince(started) * 1000)
        // Diagnostics only: whether the in-page fetch (the path that
        // carries the page session) delivered bytes or fell back
        // silently. Host + byte count + elapsed + the page-reported
        // error text only, never the URL. The error text is what
        // tells a hung fetch (no error posted) from a rejected one
        // (HTTP status).
        let errText = state.error.map { " error=\(String($0.prefix(120)))" } ?? ""
        MJRLog("[DL] pagefetch host=\(URL(string: media.url)?.host ?? "-") bytes=\(result?.count ?? -1) errored=\(state.error != nil) ms=\(elapsed)\(errText)")
        return result
    }

    /// One chunk (or the done/error marker) of a blob fetch, posted
    /// from the page through the mjrMediaBlob handler.
    func onBlobMessage(_ body: [String: Any]) {
        guard let id = body["id"] as? String, let state = blobFetches[id] else { return }
        state.lock.lock()
        if let error = body["error"] as? String { state.error = error }
        if let total = body["total"] as? Int { state.expectedTotal = total }
        if let chunk = body["chunk"] as? String,
           let index = body["index"] as? Int,
           let data = Data(base64Encoded: chunk) {
            state.chunks[index] = data
        }
        let done = body["done"] as? Bool ?? false
        let received = state.chunks.values.reduce(0) { $0 + $1.count }
        let expected = state.expectedTotal
        state.lock.unlock()
        if expected > 0 {
            blobProgress[id] = min(1, Double(state.chunks.count) / Double(expected))
        } else if received > 0 {
            blobProgress[id] = 0.05
        }
        if done || state.error != nil {
            blobProgress[id] = state.error == nil ? 1 : 0
            state.tryFinish()
        }
    }

    /// One live media report from the page's fetch/XHR hooks
    /// (mjrLiveMedia handler). Only the selected tab's reports merge
    /// into detectedMedia, mirroring the scans; the media-detection
    /// switch gates both the script and this handler.
    func onLiveMediaMessage(tabID: UUID, body: [String: Any]) {
        guard latestSettings.mediaDetectionEnabled,
              tabID == selectedID,
              let url = body["url"] as? String, !url.isEmpty,
              url.hasPrefix("http") else { return }
        let kind = body["kind"] as? String ?? ""
        let title = (body["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == "videoplayback" {
            let itag = body["itag"] as? String ?? ""
            let mime = body["mime"] as? String ?? ""
            if mime.hasPrefix("audio/") {
                if let rank = MediaDetector.YouTubeFormat.audioRanks[itag], rank < liveBestAudioRank {
                    liveBestAudioRank = rank
                    liveBestAudioURL = url
                    detectedMedia = detectedMedia.map { item in
                        guard item.kind == .youtube, item.audioURL == nil else { return item }
                        var copy = item; copy.audioURL = url; return copy
                    }
                }
                return
            }
            guard let label = MediaDetector.YouTubeFormat.videoLabel(itag: itag, mime: mime) else { return }
            mergeLiveMedia(GrabbedMedia(url: url, kind: .youtube,
                                        label: "YouTube \(label)",
                                        audioURL: liveBestAudioURL,
                                        videoTitle: title.isEmpty ? nil : title))
            return
        }
        let lower = String(url.split(separator: "?")[0]).lowercased()
        let mediaKind: GrabbedMedia.Kind
        if lower.hasSuffix(".m3u8") { mediaKind = .playlist }
        else if lower.hasSuffix(".mpd") { mediaKind = .dash }
        else if lower.hasSuffix(".m4a") || lower.hasSuffix(".mp3") || lower.hasSuffix(".ogg") { mediaKind = .audio }
        else { mediaKind = .video }
        mergeLiveMedia(GrabbedMedia(url: url, kind: mediaKind,
                                    label: mediaKind == .playlist ? "HLS playlist" : (mediaKind == .dash ? "DASH manifest" : "Video"),
                                    videoTitle: title.isEmpty ? nil : title))
    }

    private func mergeLiveMedia(_ item: GrabbedMedia) {
        guard !detectedMedia.contains(where: { $0.url == item.url }) else { return }
        detectedMedia.append(item)
        if detectedMedia.count > 50 { detectedMedia = Array(detectedMedia.prefix(50)) }
    }

    // MARK: Background playback + Picture in Picture

    /// Keeps the page looking "visible" to its own scripts so players
    /// (notably YouTube) do not pause themselves when the app goes to the
    /// background. Only installed while background playback is enabled.
    static let backgroundPlaybackScript = """
    (function() {
      if (window.__mjrBgPlayback) return;
      window.__mjrBgPlayback = true;
      try {
        Object.defineProperty(document, 'hidden', { get: function() { return false; }, configurable: true });
        Object.defineProperty(document, 'visibilityState', { get: function() { return 'visible'; }, configurable: true });
        Object.defineProperty(document, 'webkitHidden', { get: function() { return false; }, configurable: true });
        Object.defineProperty(document, 'webkitVisibilityState', { get: function() { return 'visible'; }, configurable: true });
      } catch (e) {}
      try { document.hasFocus = function() { return true; }; } catch (e2) {}
      document.addEventListener('visibilitychange', function(e) { e.stopImmediatePropagation(); }, true);
      window.addEventListener('pagehide', function(e) { e.stopImmediatePropagation(); }, true);
    })();
    """

    /// Lifts a site's own fixed/sticky bottom bar (its bottom nav) above
    /// the floating browser chrome. Scroll padding alone cannot move
    /// such bars: `position: fixed; bottom: 0` ignores the scroll view's
    /// content inset, so on pages like the LAN inspection app the site
    /// nav ended up behind the address pill. The script watches the DOM
    /// (SPA view switches included) and shifts any bar pinned to the
    /// viewport bottom up by the chrome height Swift sends via
    /// `__mjrSetChromeBottom`. Bars sized by top+height ignore `bottom`,
    /// so those get a translateY nudge instead, preserving any transform
    /// they already had. Full-screen overlays and tall elements are
    /// never touched.
    /// Pinch-to-zoom for every site: rewrites the viewport meta tag to
    /// drop the scale locks (user-scalable=no, maximum-scale=1) that
    /// forbid two-finger zoom — the inspection app sets
    /// user-scalable=no, which is why finger zoom stopped working
    /// there. Width, initial-scale and viewport-fit are kept, so the
    /// layout at load is identical; only zooming is unlocked, up to
    /// 10x. A MutationObserver re-fixes the tag if the page (or an
    /// SPA route change) rewrites it. Guarded against double-install.
    static let pinchZoomScript = """
    (function () {
      if (window.__mjrPinchZoomInstalled) return;
      window.__mjrPinchZoomInstalled = true;
      function fixViewport() {
        var metas = document.querySelectorAll('meta[name="viewport"]');
        for (var i = 0; i < metas.length; i++) {
          var content = metas[i].getAttribute('content') || '';
          var parts = content.split(',');
          var kept = [];
          for (var j = 0; j < parts.length; j++) {
            var p = parts[j].trim().toLowerCase();
            if (p.indexOf('user-scalable') === 0) continue;
            if (p.indexOf('maximum-scale') === 0) continue;
            if (p.indexOf('minimum-scale') === 0) continue;
            kept.push(parts[j].trim());
          }
          kept.push('maximum-scale=10');
          kept.push('user-scalable=yes');
          var next = kept.join(', ');
          if (next !== content) metas[i].setAttribute('content', next);
        }
      }
      fixViewport();
      function watch() {
        if (document.head) {
          var observer = new MutationObserver(function () { fixViewport(); });
          observer.observe(document.head, { childList: true, subtree: true, attributes: true, attributeFilter: ['content'] });
        } else {
          setTimeout(watch, 50);
        }
      }
      watch();
    })();
    """

    static let bottomBarLiftScript = """
(function () {
  if (window.__mjrLiftInstalled) return;
  window.__mjrLiftInstalled = true;
  var ORIG_BOTTOM = 'data-mjr-orig-bottom';
  var ORIG_TRANSFORM = 'data-mjr-orig-transform';
  var ORIG_TRANSLATE = 'data-mjr-orig-translate';
  var ORIG_TOP = 'data-mjr-orig-top';
  var ORIG_TRANSITION = 'data-mjr-orig-transition';
  var NAT_CB = 'data-mjr-nat-cb';
  var LIFT_PX = 'data-mjr-lift-px';
  var DEAD_PX = 'data-mjr-dead-px';
  var LIFT_KIND_DIALOG = 'data-mjr-lift-dialog';
  var LIFT_KIND_SHEET = 'data-mjr-lift-sheet';
  var LIFT_BOTTOM = 'data-mjr-lift-bottom';
  var RELEASE_VOTES = 'data-mjr-release-votes';
  var DRAWER_PAD = 'data-mjr-drawer-pad';
  var DRAWER_PAD_TARGET = 'data-mjr-pad-target';
  var ORIG_PAD_BOTTOM = 'data-mjr-orig-pad-bottom';
  var ORIG_MARGIN_TOP = 'data-mjr-orig-margin-top';
  var TOP_SHIFT = 'data-mjr-top-shift';
  var BODY_PAD_ATTR = 'data-mjr-orig-body-pad';
  var SHEET_STRETCHED = 'data-mjr-sheet';
  var COVERED = 'data-mjr-covered';
  var lastScrollAt = 0;
  var lastPostedClearance = null;
  var noBarPosted = false;
  var mo = null;
  var vvRafId = null;
  var APPLIED_TRANSFORM_ATTR = 'data-mjr-applied-transform';
  function postLiftGeometry(clearance) {
    try {
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.mjrLiftGeometry) {
        window.webkit.messageHandlers.mjrLiftGeometry.postMessage({ clearance: clearance });
      }
    } catch (e) {}
  }
  var ORIG_BG = 'data-mjr-orig-bg';
  var ORIG_SHADOW = 'data-mjr-orig-shadow';
  var ORIG_PIVOT = 'data-mjr-pivot';
  var ORIG_PIVOT_FW = 'data-mjr-orig-pivot-fw';
  var ORIG_PIVOT_RADIUS = 'data-mjr-orig-pivot-radius';
  var ORIG_PIVOT_BG = 'data-mjr-orig-pivot-bg';
  var ORIG_GLASS = 'data-mjr-glass';
  var ORIG_BF = 'data-mjr-orig-bf';
  var ORIG_WBF = 'data-mjr-orig-wbf';
  var ORIG_BORDER = 'data-mjr-orig-bordertop';
  var ORIG_RADIUS = 'data-mjr-orig-radius';
  var ORIG_LEFT = 'data-mjr-orig-left';
  var ORIG_RIGHT = 'data-mjr-orig-right';
  var ORIG_WIDTH = 'data-mjr-orig-width';
  var lifted = [];
  var lostBarSigs = [];
  var paddedDrawers = [];
  var scheduled = false;
  var lastApply = 0;
  var hadBar = false;
  var probe = null;
  // Per-pass memo for contentGeometry (audit M8): one descendant
  // scan per bar per apply() pass instead of 2-3. Cleared at the
  // start and end of every apply() so no stale geometry survives
  // into the next pass.
  var vcbMemo = new Map();
  function log(msg) { try { console.log('[MJR lift] ' + msg); } catch (e) {} }
  function describe(el) {
    var s = el.tagName ? el.tagName.toLowerCase() : '?';
    if (el.id) s += '#' + el.id;
    var cn = el.className;
    if (typeof cn === 'string' && cn) s += '.' + cn.split(' ').join('.');
    return s;
  }
  // The page may be zoomed (per-site CSS zoom on <body> scales every
  // rendered rect, while window.innerHeight stays in CSS px). A hidden
  // 100px probe measures the effective zoom so all comparisons below
  // happen in CSS px. If inline styles are blocked the probe stays a
  // zero-height empty div and the fallback is 1.
  function zoom() {
    try {
      if (!document.body) return 1;
      if (!probe || !probe.isConnected) {
        probe = document.createElement('div');
        probe.id = '__mjrZoomProbe';
        probe.style.position = 'fixed';
        probe.style.left = '0';
        probe.style.top = '0';
        probe.style.width = '100px';
        probe.style.height = '100px';
        probe.style.visibility = 'hidden';
        probe.style.pointerEvents = 'none';
        probe.style.zIndex = '-1';
        document.body.appendChild(probe);
      }
      var h = probe.getBoundingClientRect().height;
      if (h > 0) return h / 100;
    } catch (e) {}
    return 1;
  }
  function cssRect(el, z) {
    var r = el.getBoundingClientRect();
    return { top: r.top / z, bottom: r.bottom / z, height: r.height / z, width: r.width / z };
  }
  function rectIsBar(r, vh, px, slack) {
    if (r.height <= 0 || r.height > vh * 0.45) return false;
    if (r.width < 40) return false;
    if (r.top < vh * 0.5) return false;
    if (Math.abs(r.bottom - vh) <= slack) return true;
    if (px > 0 && Math.abs(r.bottom - (vh - px)) <= slack) return true;
    return false;
  }
  function isLastVisibleChild(node, parent) {
    var kids = parent.children;
    for (var i = kids.length - 1; i >= 0; i--) {
      var k = kids[i];
      var kcs = window.getComputedStyle(k);
      if (kcs.display === 'none') continue;
      if (k.getBoundingClientRect().height <= 0) continue;
      return k === node;
    }
    return false;
  }
  function isShellBar(el, z) {
    var cs = window.getComputedStyle(el);
    if (cs.position !== 'static' && cs.position !== 'relative') return false;
    var node = el;
    while (node) {
      var parent = node.parentElement;
      if (!parent) return false;
      if (!isLastVisibleChild(node, parent)) return false;
      var pr = cssRect(parent, z);
      if (Math.abs(pr.height - window.innerHeight) <= 4 && Math.abs(pr.top) <= 4) return true;
      if (parent === document.documentElement) return false;
      node = parent;
    }
    return false;
  }
  // Dialogs and notice bars are NOT site navigation: a signed-out
  // notice, cookie consent bar or modal sheet pinned to the viewport
  // bottom must keep its own background and position. Lifting one
  // and clearing its background (as a nav bar) leaves it
  // transparent, with page text showing through. Real nav bars
  // have short labels; notices carry a sentence, so the text
  // check needs a sentence-length message plus a notice marker,
  // and stays inside notice-sized elements only.
  function isDialogOrNotice(el) {
    try {
      var role = (el.getAttribute('role') || '').toLowerCase();
      if (role === 'dialog' || role === 'alertdialog' || role === 'alert') return true;
      if (el.getAttribute('aria-modal') === 'true') return true;
      var txt = (el.innerText || '').trim();
      if (txt.length < 40 || txt.length > 800) return false;
      var lower = txt.toLowerCase();
      if (lower.indexOf('telah logout') >= 0) return true;
      if (lower.indexOf('signed out') >= 0) return true;
      if (lower.indexOf('you have been logged out') >= 0) return true;
      if (lower.indexOf('cookie') >= 0) return true;
      if (lower.indexOf('consent') >= 0) return true;
      if (lower.indexOf('persetujuan') >= 0) return true;
    } catch (e) {}
    return false;
  }
  function isBottomBar(el, px, slack, z) {
    if (!(el instanceof HTMLElement)) return false;
    var cs = window.getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden') return false;
    var vh = window.innerHeight;
    var r = cssRect(el, z);
    if (!rectIsBar(r, vh, px, slack)) {
      // Kotak menggantung di bawah viewport tapi isi yang kelihatan
      // berakhir di tepi bawah layar (pivot bar YouTube, log TABDBG-YT
      // v1.5: box bottom 881 padahal vh 793, isi berakhir ~847, dalam
      // slack 70 — script sempat lift eff=124 lalu melepasnya karena
      // gerbang kotak ini): terima dari tepi bawah ISI, bukan kotak.
      // Gerbang atas/tinggi/lebar tetap dari kotak, dan gantungan
      // dibatasi 200px, supaya elemen yang jauh dari bawah tidak lolos.
      var hang = r.bottom - vh;
      if (hang <= 0 || hang > 200) return false;
      var cb = visibleContentBottom(el, z);
      if (cb === -Infinity) return false;
      if (r.height <= 0 || r.height > vh * 0.45) return false;
      if (r.width < 40) return false;
      if (r.top < vh * 0.5) return false;
      if (Math.abs(cb - vh) > slack && !(px > 0 && Math.abs(cb - (vh - px)) <= slack)) return false;
    }
    if (isDialogOrNotice(el)) return false;
    if (isDockedSheet(el, z)) return false;
    var pos = cs.position;
    if (pos === 'fixed' || pos === 'sticky' || pos === 'absolute') {
      // Bar kosong (slot iklan yang tidak terisi, banner kosong) tidak
      // punya konten yang perlu dilindungi dari pil: mengangkatnya hanya
      // memarkir kotak kaca kosong yang melayang di halaman (iklan
      // bottom-anchor MediaFire, v1.1.10). Bar berisi konten tetap diangkat.
      if (visibleContentBottom(el, z) === -Infinity) return false;
      return true;
    }
    return isShellBar(el, z);
  }
  // v1.2.56: bar chrome (fixed/sticky/absolute) yang digeser halaman
  // ke bawah viewport (hide-on-scroll: kotak menggantung ratusan px
  // di bawah layar, log TABDBG-YT v1.5) tetap dipertahankan
  // terangkat: yang pergi hanya posisinya, bukan elemennya.
  // Gerbang kotak sama dengan fallback isBottomBar, TANPA gerbang
  // bawah/isi — gantungan berapa pun diterima karena lift()
  // mengimbanginya lewat hang. Konten alur (static/relative) tetap
  // lewat jalur rilis biasa, supaya tombol/kartu yang cuma mampir
  // di bawah layar saat scroll tidak menempel jadi pil melayang.
  function isSlidBar(el, px, z) {
    if (!(el instanceof HTMLElement)) return false;
    var cs = window.getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden') return false;
    var pos = cs.position;
    if (pos !== 'fixed' && pos !== 'sticky' && pos !== 'absolute') return false;
    if (isDialogOrNotice(el)) return false;
    if (isDockedSheet(el, z)) return false;
    var vh = window.innerHeight;
    var r = cssRect(el, z);
    if (r.height <= 0 || r.height > vh * 0.45) return false;
    if (r.width < 40) return false;
    if (r.top < vh * 0.5) return false;
    if (r.bottom <= vh) return false;
    if (visibleContentBottom(el, z) === -Infinity) return false;
    return true;
  }
  // Tall bottom-anchored panels (bottom sheets): taller than a nav
  // bar, up to 92% of the viewport so fullscreen takeovers stay
  // put. Their content is the working area (unlike a short notice),
  // so they lift even with a dialog role; the sheet keeps its own
  // opaque background and styling, only its position moves.
  function isBottomSheet(el, px, z) {
    if (!(el instanceof HTMLElement)) return false;
    var cs = window.getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden') return false;
    var pos = cs.position;
    if (pos !== 'fixed' && pos !== 'sticky' && pos !== 'absolute') return false;
    if (isDockedSheet(el, z)) return false;
    var r = cssRect(el, z);
    var vh = window.innerHeight;
    if (r.height <= vh * 0.45 || r.height > vh * 0.92) return false;
    if (r.width < 40) return false;
    if (Math.abs(r.bottom - vh) <= 70) return true;
    if (px > 0 && Math.abs(r.bottom - (vh - px)) <= 70) return true;
    return false;
  }
  // Centered modal dialogs whose action button sits under the pill:
  // a tall panel inside a fullscreen fixed overlay (or fixed itself),
  // or a short real modal (dialog role, aria-modal, or overlay
  // child), whose bottom edge lies in the pill's occlusion zone with
  // a visible control occluded down there. Lifts like a sheet:
  // position only, opaque background kept. Short nav bars never
  // qualify (no modal role, no overlay ancestor), so the glass-bar
  // treatment for YouTube/Vidio bars is untouched; panels holding
  // a password field never move (login forms stay put).
  // v1.1.11: lembar dialog yang nempel di bawah viewport (bottom sheet,
  // mis. Overlay Summary GitHub) — dikenali dari tag/role dialog +
  // posisi bawahnya menempel ke viewport. Lembar seperti ini JANGAN
  // diangkat: lift mendorongnya ke tengah layar dan menutupi konten
  // halaman (dialog Summary run GitHub keangkat 158px). Isi bawahnya
  // diangkat lewat padding seperti drawer (padDrawer), bukan lift.
  // v1.1.12: lembar yang sudah direntangkan ke 92vh tetap dihitung
  // docked (atribut data-mjr-sheet + batas tinggi naik ke 96% vh).
  function isDockedSheet(el, z) {
    if (!(el instanceof HTMLElement)) return false;
    var cs = window.getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden') return false;
    if (el.getAttribute && el.getAttribute(SHEET_STRETCHED) === '1') return true;
    var tag = (el.tagName || '').toUpperCase();
    var role = (el.getAttribute && (el.getAttribute('role') || '').toLowerCase()) || '';
    var isDialog = tag === 'DIALOG' || role === 'dialog' || role === 'alertdialog' || (el.getAttribute && el.getAttribute('aria-modal') === 'true');
    if (!isDialog) return false;
    var vh = window.innerHeight;
    var vw = window.innerWidth;
    var r = cssRect(el, z);
    if (r.height < 80 || r.height >= vh * 0.96 || r.width < 40) return false;
    if (r.bottom < vh - 8) return false;
    return true;
  }
  // Lembar dialog yang menempel di bawah (docked sheet) dibuat
  // lebih tinggi (92vh) supaya isinya tidak terpotong pil bawah.
  // Umum untuk semua situs (audit M10): gerbangnya geometri
  // isDockedSheet, bukan host/class situs. Tanpa !important —
  // inline style biasa sudah mengalahkan aturan class situs, dan
  // situs tetap bisa merebut tingginya kembali sendiri.
  function stretchDockedSheet(el, z) {
    if (!isDockedSheet(el, z)) return false;
    try {
      el.style.height = '92vh';
      el.style.maxHeight = '92vh';
      el.setAttribute(SHEET_STRETCHED, '1');
      return true;
    } catch (e) { return false; }
  }
  function isOccludedDialog(el, px, z) {
    if (!(el instanceof HTMLElement)) return false;
    var cs = window.getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden') return false;
    if (el.querySelector('input[type="password"]')) return false;
    var vh = window.innerHeight;
    var vw = window.innerWidth;
    var r = cssRect(el, z);
    if (r.height <= 0 || r.width < 40) return false;
    if (r.height >= vh * 0.95 && r.width >= vw * 0.95) return false;
    // v1.1.3: panel setinggi layar yang nempel ke atas (drawer navigasi,
    // mis. drawer GitHub) jangan diangkat: isinya bisa di-scroll sendiri,
    // dan mengangkatnya justru mendorong header + item atas keluar viewport.
    if (r.top <= 8 && r.height >= vh * 0.9) return false;
    if (isDockedSheet(el, z)) return false;
    if (r.top >= vh || r.bottom <= 0) return false;
    var occludeLine = vh - px - 8;
    if (r.bottom <= occludeLine || r.bottom > vh + 70) return false;
    var role = (el.getAttribute('role') || '').toLowerCase();
    var modalRole = role === 'dialog' || role === 'alertdialog' || role === 'alert' || el.getAttribute('aria-modal') === 'true';
    var pos = cs.position;
    var selfAnchored = pos === 'fixed' || pos === 'sticky' || pos === 'absolute';
    var overlayAncestor = false;
    var node = el.parentElement;
    var depth = 0;
    while (node && depth < 5) {
      var pcs = window.getComputedStyle(node);
      if (pcs.position === 'fixed') {
        var pr = cssRect(node, z);
        if (pr.height >= vh * 0.95 && pr.width >= vw * 0.95) { overlayAncestor = true; break; }
      }
      node = node.parentElement;
      depth++;
    }
    var tall = r.height > vh * 0.45;
    if (tall) { if (!selfAnchored && !overlayAncestor) return false; }
    else { if (!modalRole && !overlayAncestor) return false; }
    // v1.1.4: tolak juga bila elemen ini berada di dalam panel setinggi
    // layar yang nempel ke atas (drawer navigasi, mis. drawer GitHub).
    // v1.1.3 hanya menolak dialognya sendiri, padahal script lalu
    // mengangkat wadah di dalamnya (ScrollableRegion) — geserannya sama.
    // Syarat lebar < 95% membedakan panel drawer dari backdrop modal
    // (selebar layar) dan dari html/body, jadi modal tengah tetap terangkat.
    var anc = el.parentElement;
    var adepth = 0;
    while (anc && adepth < 6) {
      var ar = cssRect(anc, z);
      if (ar.top <= 8 && ar.height >= vh * 0.9 && ar.width < vw * 0.95) return false;
      anc = anc.parentElement;
      adepth++;
    }
    var ctrls = el.querySelectorAll('button, a[href], input, select, textarea, [role="button"]');
    for (var i = 0; i < ctrls.length; i++) {
      var c = ctrls[i];
      var ccs = window.getComputedStyle(c);
      if (ccs.display === 'none' || ccs.visibility === 'hidden') continue;
      var cr = cssRect(c, z);
      if (cr.height <= 0 || cr.width <= 0) continue;
      if (cr.bottom > occludeLine) return true;
    }
    return false;
  }
  function parentOf(el) {
    if (el.parentElement) return el.parentElement;
    var root = el.getRootNode ? el.getRootNode() : null;
    if (root && root instanceof ShadowRoot) return root.host;
    return null;
  }
  function elementChildren(root) {
    if (root.children) return root.children;
    var out = [];
    var nodes = root.childNodes || [];
    for (var i = 0; i < nodes.length; i++) if (nodes[i].nodeType === 1) out.push(nodes[i]);
    return out;
  }
  function deepestAtPoint(el, x, y) {
    var node = el;
    while (node && node.shadowRoot) {
      var kids = elementChildren(node.shadowRoot);
      var found = null;
      for (var i = kids.length - 1; i >= 0; i--) {
        var r = kids[i].getBoundingClientRect();
        if (x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) { found = kids[i]; break; }
      }
      if (!found) break;
      node = found;
    }
    return node;
  }
  function barFromHit(el, px, z) {
    var node = el;
    var found = null;
    while (node && node !== document.documentElement) {
      if (node instanceof HTMLElement && (isBottomBar(node, px, 70, z) || isBottomSheet(node, px, z) || isOccludedDialog(node, px, z))) found = node;
      node = parentOf(node);
    }
    return found;
  }
  // v1.1.5: panel setinggi layar yang nempel ke atas (drawer navigasi)
  // tidak boleh diangkat (v1.1.3/v1.1.4), TAPI isinya bisa ketutup chrome
  // bawah MJR Browser: area scroll-nya (DialogOverflowWrapper GitHub, tinggi 729,
  // scrollHeight == clientHeight) tidak bisa di-scroll, jadi repo paling
  // bawah (top 692-724) duduk di belakang chrome (120px) dan tidak bisa
  // diklik. Solusinya bukan geser panelnya, melainkan beri padding-bottom
  // pada area scroll-nya sebesar tinggi chrome + 24: scrollHeight
  // bertambah, drawer jadi bisa di-scroll sampai konten terakhir naik ke
  // atas chrome. Header tetap di tempat.
  // v1.2.36: sebuah panel hanya boleh digeser margin-top-nya kalau
  // posisinya TIDAK ikut scroll dokumen — dirinya sendiri atau salah
  // satu ancestor-nya position:fixed (panel di dalam backdrop fixed
  // ikut terhitung). Elemen static/relative di alur normal punya
  // rect.top yang bergerak bersama scrollY, jadi "top < -2" adalah
  // keadaan normalnya, bukan cacat yang harus dikoreksi: menggesernya
  // dengan margin-top sebesar -top sama dengan menambah tinggi dokumen
  // sebesar scrollY tiap pass, dan halaman membeku (log [SCR-DBG]:
  // scrollHeight - scrollY konstan, dokumen tumbuh secepat scroll).
  // Sticky sengaja tidak dihitung: top-nya bergerak bersama scroll
  // sampai menempel, jadi koreksi margin akan melawan scroll juga.
  function isScrollDetached(el) {
    try {
      var node = el;
      var depth = 0;
      while (node && node !== document.body && node !== document.documentElement && depth < 10) {
        if (node instanceof Element && window.getComputedStyle(node).position === 'fixed') return true;
        node = parentOf(node);
        depth++;
      }
    } catch (e) {}
    return false;
  }
  function isDrawerPanelGeometry(el, z) {
    if (!(el instanceof HTMLElement)) return false;
    var cs = window.getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden') return false;
    var vh = window.innerHeight;
    var vw = window.innerWidth;
    var r = cssRect(el, z);
    if (r.height <= 0 || r.width < 40) return false;
    if (r.top > 8 || r.height < vh * 0.9 || r.width >= vw * 0.95) return false;
    // v1.2.36: tanpa ini, wadah konten halaman biasa (tinggi,
    // selebar viewport, sudah ter-scroll ke atas) lolos sebagai
    // "drawer" dan fixDrawerTop menumbuhkan dokumen sebesar scrollY.
    if (!isScrollDetached(el)) return false;
    return true;
  }
  function isDrawerPanel(el, px, z) {
    if (!isDrawerPanelGeometry(el, z)) return false;
    var vh = window.innerHeight;
    var occludeLine = vh - px - 8;
    var ctrls = el.querySelectorAll('button, a[href], input, select, textarea, [role="button"]');
    for (var i = 0; i < ctrls.length; i++) {
      var c = ctrls[i];
      var ccs = window.getComputedStyle(c);
      if (ccs.display === 'none' || ccs.visibility === 'hidden') continue;
      var cr = cssRect(c, z);
      if (cr.height <= 0 || cr.width <= 0) continue;
      if (cr.bottom > occludeLine) return true;
    }
    return false;
  }
  // v1.1.11: lembar dialog bawah (isDockedSheet) yang punya kontrol di
  // zona ketutup chrome — seperti drawer, isinya diangkat lewat padding
  // pada area scroll-nya (padDrawer), bukan lewat lift.
  function isBottomSheetPanel(el, px, z) {
    if (!isDockedSheet(el, z)) return false;
    var vh = window.innerHeight;
    var occludeLine = vh - px - 8;
    var ctrls = el.querySelectorAll('button, a[href], input, select, textarea, [role="button"]');
    for (var i = 0; i < ctrls.length; i++) {
      var c = ctrls[i];
      var ccs = window.getComputedStyle(c);
      if (ccs.display === 'none' || ccs.visibility === 'hidden') continue;
      var cr = cssRect(c, z);
      if (cr.height <= 0 || cr.width <= 0) continue;
      if (cr.bottom > occludeLine) return true;
    }
    return false;
  }
  function sheetFromHit(el, px, z) {
    var node = el;
    var found = null;
    while (node && node !== document.documentElement) {
      if (node instanceof HTMLElement && isBottomSheetPanel(node, px, z)) found = node;
      node = parentOf(node);
    }
    return found;
  }
  function drawerScrollTarget(el, z) {
    var best = null;
    var bestH = 0;
    var selfCs = window.getComputedStyle(el);
    if ((selfCs.overflowY === 'auto' || selfCs.overflowY === 'scroll') && el.clientHeight > bestH) { best = el; bestH = el.clientHeight; }
    var all = el.querySelectorAll('*');
    for (var i = 0; i < all.length; i++) {
      var c = all[i];
      var cs = window.getComputedStyle(c);
      if (cs.overflowY !== 'auto' && cs.overflowY !== 'scroll') continue;
      if (c.clientHeight > bestH) { bestH = c.clientHeight; best = c; }
    }
    return best;
  }
  function padDrawer(el, px, z) {
    var target = drawerScrollTarget(el, z);
    if (!target) return 0;
    var pad = Math.max(0, px + 24);
    if (!target.hasAttribute(ORIG_PAD_BOTTOM)) target.setAttribute(ORIG_PAD_BOTTOM, target.style.paddingBottom || '');
    target.style.paddingBottom = pad + 'px';
    target.setAttribute(DRAWER_PAD_TARGET, '1');
    el.setAttribute(DRAWER_PAD, String(pad));
    return pad;
  }
  function restoreDrawerPad(el) {
    var t = null;
    if (el.hasAttribute(DRAWER_PAD_TARGET)) t = el;
    else {
      try { t = el.querySelector('[' + DRAWER_PAD_TARGET + ']'); } catch (e) { t = null; }
    }
    if (t) {
      t.style.paddingBottom = t.getAttribute(ORIG_PAD_BOTTOM) || '';
      t.removeAttribute(ORIG_PAD_BOTTOM);
      t.removeAttribute(DRAWER_PAD_TARGET);
    }
    if (el.hasAttribute(ORIG_MARGIN_TOP)) {
      el.style.marginTop = el.getAttribute(ORIG_MARGIN_TOP) || '';
      el.removeAttribute(ORIG_MARGIN_TOP);
      el.removeAttribute(TOP_SHIFT);
    }
    el.removeAttribute(DRAWER_PAD);
    el.removeAttribute(RELEASE_VOTES);
  }
  // v1.2.27: panel drawer yang puncaknya melewati tepi atas viewport
  // (kasus dialog sidebar GitHub: backdrop fixed-nya lebih pendek dari
  // viewport — 563px dari 793px — lalu dialog setinggi viewport
  // dipusatkan di dalamnya, sehingga top-nya -115 dan baris atas
  // terpotong). Koreksi umum, bukan per-situs: geser panel ke bawah
  // lewat margin-top sampai top-nya 0, ditegaskan ulang tiap pass
  // seperti padDrawer, dipulihkan saat panel dilepas. Shift yang
  // sudah diterapkan dikurangkan dulu supaya tidak menumpuk.
  // v1.2.36: hanya untuk panel yang posisinya tidak ikut scroll
  // (isScrollDetached) — dialog GitHub v1.2.27 ada di dalam backdrop
  // fixed sehingga tetap lolos; wadah konten halaman biasa tidak.
  function fixDrawerTop(el, z) {
    var r = cssRect(el, z);
    var applied = parseFloat(el.getAttribute(TOP_SHIFT) || '0') || 0;
    var naturalTop = r.top - applied;
    // Elemen yang ikut scroll dokumen tidak pernah digeser: need
    // dipaksa 0 supaya jalur di bawah memulihkan margin yang mungkin
    // sudah diterapkan pass sebelumnya.
    var need = (!isScrollDetached(el) || naturalTop >= -2) ? 0 : Math.round(-naturalTop);
    if (need === applied) return need;
    if (!el.hasAttribute(ORIG_MARGIN_TOP)) el.setAttribute(ORIG_MARGIN_TOP, el.style.marginTop || '');
    var orig = parseFloat(el.getAttribute(ORIG_MARGIN_TOP) || '0') || 0;
    if (need > 0) {
      el.style.marginTop = (orig + need) + 'px';
      el.setAttribute(TOP_SHIFT, String(need));
    } else {
      el.style.marginTop = el.getAttribute(ORIG_MARGIN_TOP) || '';
      el.removeAttribute(TOP_SHIFT);
    }
    return need;
  }
  // v1.2.15: panel konten yang di-scroll di dalam halaman, bukan di
  // window — kasus playlist YouTube: daftar item bergulir di dalam
  // div.engagement-panel-content-wrapper setinggi 246px (y 389..635),
  // sementara window.scrollY tetap 0 dan body position:fixed. Ujung
  // bawah kotak scroll itu berhenti DI ATAS pil, jadi item baru
  // menyembul dari atas pil, bukan mengalir dari balik navbar bawah.
  // Perbaikannya: ujung bawah kotak scroll (dan ancestor yang
  // memotongnya) diperpanjang sampai tepi bawah viewport, dengan
  // padding-bottom di dalam seperti padDrawer supaya item terakhir
  // tetap bisa naik sampai bersih dari pil. Scrim zona bawah
  // (ytw-scrim) tidak disentuh: log perangkat membuktikan latarnya
  // sudah transparan. Dialog/sheet/modal tidak
  // pernah disentuh: dicek di tiap ancestor. Semua nilai asli
  // disimpan di atribut dan dikembalikan saat panel menutup.
  var PANEL_EXT = 'data-mjr-panel-ext';
  var PANEL_ORIG_H = 'data-mjr-orig-height';
  var PANEL_ORIG_MAXH = 'data-mjr-orig-maxheight';
  var PANEL_ORIG_BOTTOM = 'data-mjr-orig-pbottom';
  var PANEL_ORIG_PAD = 'data-mjr-orig-ppad';
  var PANEL_ORIG_TOP = 'data-mjr-orig-ptop';
  var PANEL_SPAN = 'data-mjr-panel-span';
  var extendedPanels = [];
  function isPanelDialog(el) {
    var node = el;
    while (node && node !== document.documentElement) {
      if (node instanceof HTMLElement) {
        if (isDialogOrNotice(node)) return true;
        var role = (node.getAttribute('role') || '').toLowerCase();
        if (role === 'dialog' || role === 'alertdialog') return true;
        if (node.getAttribute('aria-modal') === 'true') return true;
        if (node.tagName === 'DIALOG') return true;
        // v1.2.16: penanda lift (LIFT_KIND_DIALOG/SHEET) sengaja TIDAK dicek di sini.
        // Lift script sendiri menandai panel engagement YouTube sebagai sheet/dialog
        // saat panel meluncur masuk, dan pembukuan itu tidak boleh mem-veto extension
        // scroller di dalam panel. Dialog sungguhan tetap ketangkap lewat role,
        // aria-modal, tag DIALOG, dan isDialogOrNotice di atas.
      }
      node = parentOf(node);
    }
    return false;
  }
  // v1.2.21: panel fullscreen YouTube (kelas is-fullscreen di renderer)
  // harus dimiliki YouTube sendiri — extension dilepas supaya header/X/
  // handle kembali terlihat dan panel bisa ditutup. Kelas saja tidak
  // cukup (bisa menempel saat animasi kembali): minta juga scroller
  // mulai di atas viewport (setengah: top ~389).
  // v1.2.51: kelas is-fullscreen saja tidak cukup — wadah
  // pemain PiP/miniplayer juga bisa membawanya sementara
  // panelnya sama sekali bukan fullscreen. Minta juga kotak
  // pembawa kelas itu benar-benar menutupi viewport (lebar
  // dan tinggi >= 90% viewport) dan scroller mulai di atas
  // viewport, supaya panel PiP tidak dilepas tiap pass.
  function panelIsFullscreen(el, z) {
    var node = el;
    var hops = 0;
    while (node && node !== document.body && node !== document.documentElement && hops < 6) {
      if (node instanceof HTMLElement) {
        var cls = node.className;
        if (typeof cls === 'string' && (' ' + cls + ' ').indexOf(' is-fullscreen ') !== -1) {
          var r0 = cssRect(el, z);
          if (r0.top > 4) return false;
          var cr = cssRect(node, z);
          return cr.width >= window.innerWidth * 0.9 && cr.height >= window.innerHeight * 0.9;
        }
      }
      node = parentOf(node);
      hops++;
    }
    return false;
  }
  function isPanelScroller(el, px, z) {
    if (!(el instanceof HTMLElement)) return false;
    if (el === document.body || el === document.documentElement) return false;
    var cs = window.getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden') return false;
    if (cs.overflowY !== 'auto' && cs.overflowY !== 'scroll') return false;
    if (el.scrollHeight <= el.clientHeight + 50) return false;
    var vh = window.innerHeight;
    var r = cssRect(el, z);
    if (r.height < 120 || r.width < 40) return false;
    if (r.top >= vh * 0.75) return false;
    if (r.bottom <= vh - px - 120) return false;
    if (r.bottom >= vh - 4) return false;
    if (panelIsFullscreen(el, z)) return false;
    if (isPanelDialog(el)) return false;
    return true;
  }
  // v1.2.51: gerbang masuk longgar KHUSUS benih panel
  // YouTube (.engagement-panel-content-wrapper /
  // ytm-engagement-panel). Gerbang ketat isPanelScroller
  // menuntut ujung bawah scroller sudah berada di pita
  // sempit dekat bawah viewport, sehingga panel yang
  // YouTube render pendek (ujungnya jauh di atas pil,
  // seperti di screenshot 23:37 — daftar terpotong di
  // ~62% layar, area putih kosong di bawahnya) tidak
  // pernah masuk dan tidak pernah direntangkan. Benih
  // panel sudah spesifik YouTube, jadi pita bawah
  // tidak dipakai di sini; yang diminta tetap scroller
  // tinggi, overflow scroll, bukan dialog, dan bukan
  // fullscreen sungguhan. Leluhur tetap lewat gerbang
  // ketat. Panel yang sudah masuk dipertahankan lewat
  // stillPanelScroller seperti biasa.
  function isPanelScrollerLoose(el, px, z) {
    if (!(el instanceof HTMLElement)) return false;
    if (el === document.body || el === document.documentElement) return false;
    var cs = window.getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden') return false;
    if (cs.overflowY !== 'auto' && cs.overflowY !== 'scroll') return false;
    // v1.2.52: daftar panel YouTube di-virtualisasi — halaman hanya
    // me-render item sebanyak muat kotaknya, jadi scrollHeight ==
    // clientHeight sampai kotaknya dibesarkan (bukti perangkat 00:20 WIT:
    // wrapper 246/246, Safari 2850/306). Benih panel boleh masuk asal
    // isinya mengisi penuh kotak (bukan kotak kosong); overflow muncul
    // setelah span. Leluhur tetap lewat gerbang ketat.
    var isPanelSeedLoose = (el.tagName === 'YTM-ENGAGEMENT-PANEL') || (typeof el.className === 'string' && (' ' + el.className + ' ').indexOf(' engagement-panel-content-wrapper ') !== -1);
    if (!isPanelSeedLoose && el.scrollHeight <= el.clientHeight + 50) return false;
    if (isPanelSeedLoose && el.scrollHeight < el.clientHeight - 2) return false;
    var vh = window.innerHeight;
    var r = cssRect(el, z);
    if (r.height < vh * 0.35 || r.width < 40) return false;
    if (r.top >= vh * 0.75) return false;
    if (panelIsFullscreen(el, z)) return false;
    if (isPanelDialog(el)) return false;
    return true;
  }
  function stillPanelScroller(el, px, z) {
    if (!(el instanceof HTMLElement)) return false;
    if (el === document.body || el === document.documentElement) return false;
    var cs = window.getComputedStyle(el);
    if (cs.display === 'none' || cs.visibility === 'hidden') return false;
    if (cs.overflowY !== 'auto' && cs.overflowY !== 'scroll') return false;
    // v1.2.52: aturan longgar yang sama seperti gerbang masuk — daftar
    // virtualisasi belum punya overflow di pass pertama setelah span;
    // panel yang sudah direntangkan tidak boleh dicabut sebelum halaman
    // selesai me-render ulang daftarnya.
    var isPanelSeedStill = (el.tagName === 'YTM-ENGAGEMENT-PANEL') || (typeof el.className === 'string' && (' ' + el.className + ' ').indexOf(' engagement-panel-content-wrapper ') !== -1);
    if (!isPanelSeedStill && el.scrollHeight <= el.clientHeight + 50) return false;
    if (isPanelSeedStill && el.scrollHeight < el.clientHeight - 2) return false;
    if (isPanelDialog(el)) return false;
    return true;
  }
  function savePanelOriginals(el) {
    if (el.hasAttribute(PANEL_ORIG_H)) return;
    el.setAttribute(PANEL_ORIG_H, el.style.height || '');
    el.setAttribute(PANEL_ORIG_MAXH, el.style.maxHeight || '');
    el.setAttribute(PANEL_ORIG_BOTTOM, el.style.bottom || '');
    el.setAttribute(PANEL_ORIG_PAD, el.style.paddingBottom || '');
    el.setAttribute(PANEL_ORIG_TOP, el.style.top || '');
  }
  function extendOne(el, vh, top, px, withPad) {
    savePanelOriginals(el);
    var cs = window.getComputedStyle(el);
    var pos = cs.position;
    if (pos === 'fixed' || pos === 'absolute') el.style.bottom = '0px';
    el.style.height = Math.max(0, vh - top) + 'px';
    el.style.maxHeight = 'none';
    if (withPad !== false) el.style.paddingBottom = Math.max(0, px + 24) + 'px';
    el.setAttribute(PANEL_EXT, '1');
  }
  // v1.2.42: panel panjang YouTube (Mix/playlist) yang sudah
  // mengembang direntangkan penuh setinggi HP: atasnya sampai
  // status bar (top 0), bawahnya sampai pil browser. Tingginya
  // dihitung tiap pass dari tinggi viewport saat itu
  // (window.innerHeight — otomatis ikut HP-nya) dan posisi pil
  // dari native (window.__mjrPillTop), bukan angka tetap.
  // Syaratnya ketat supaya tidak melawan YouTube: kotak harus
  // sudah diam (extendPanelScroller hanya jalan saat top scroller
  // stabil antar-pass), harus jelas mengembang (top < 40%
  // viewport — panel setengah di ~49% tidak kena), bukan panel
  // fullscreen YouTube (kelas is-fullscreen: geometrinya milik
  // YouTube; tanpa gate ini panel yang di-span bisa dibaca
  // sebagai fullscreen lalu dilepas-pasang berulang), dan bukan
  // dialog. Kalau kotaknya diposisikan lewat transform (bukan
  // top), top:0 tidak mengubah apa-apa dan perilaku lamanya
  // (extendOne ke bawah) yang jalan — tidak ada yang rusak.
  function panelHasFullscreenClass(el) {
    var node = el;
    var hops = 0;
    while (node && node !== document.body && node !== document.documentElement && hops < 6) {
      if (node instanceof HTMLElement) {
        var cls = node.className;
        if (typeof cls === 'string' && (' ' + cls + ' ').indexOf(' is-fullscreen ') !== -1) return true;
      }
      node = parentOf(node);
      hops++;
    }
    return false;
  }
  function spanPanelBoxTop(box, vh, px, z) {
    var br = cssRect(box, z);
    if (br.top >= vh * 0.4) return false;
    if (panelHasFullscreenClass(box)) return false;
    if (isPanelDialog(box)) return false;
    var pillTop = (typeof window.__mjrPillTop === 'number' && window.__mjrPillTop > 0) ? (window.__mjrPillTop / z) : (vh - px + 20);
    savePanelOriginals(box);
    box.style.top = '0px';
    box.style.height = Math.max(0, pillTop) + 'px';
    box.style.maxHeight = 'none';
    box.setAttribute(PANEL_EXT, '1');
    box.setAttribute(PANEL_SPAN, '1');
    return true;
  }
  function extendPanelScroller(el, px, z) {
    var vh = window.innerHeight;
    var r = cssRect(el, z);
    // v1.2.21: panel sedang digeser/dianimasikan (top berubah antar-pass)
    // — jangan tulis style dulu; biarkan animasi YouTube selesai, lalu
    // terapkan sekali saat diam. Menulis tiap pass di tengah animasi
    // membuat panel kecil tersendat saat dibuka.
    var lastTop = el.__mjrLastTop;
    if (typeof lastTop === 'number' && Math.abs(r.top - lastTop) > 2) {
      el.__mjrLastTop = r.top;
      return;
    }
    el.__mjrLastTop = r.top;
    extendOne(el, vh, r.top, px);
    try {
      var curH = el.clientHeight;
      if (el.__mjrPanelH !== curH) {
        el.__mjrPanelH = curH;
        el.__mjrPanelStable = 0;
        el.dispatchEvent(new Event('scroll'));
      } else {
        el.__mjrPanelStable = (el.__mjrPanelStable || 0) + 1;
        if (el.__mjrPanelStable >= 2 && el.__mjrNudgedH !== curH) {
          el.__mjrNudgedH = curH;
          var st0 = el.scrollTop;
          var maxSt = el.scrollHeight - el.clientHeight;
          if (maxSt > 0) {
            var d = st0 < maxSt ? 1 : -1;
            el.scrollTop = st0 + d;
            requestAnimationFrame(function () { try { el.scrollTop = st0; } catch (eNudgeBack) {} });
          }
        }
      }
    } catch (eNudge) {}
    var full = r.bottom >= vh - 4;
    if (full) {
      var prevSheet = el.__mjrSheetBox;
      if (prevSheet && prevSheet.isConnected && prevSheet.hasAttribute(PANEL_EXT)) restorePanelOne(prevSheet);
      el.__mjrSheetBox = null;
    }
    var node = parentOf(el);
    var hops = 0;
    while (node && node !== document.body && node !== document.documentElement && hops < 4) {
      if (!(node instanceof HTMLElement)) break;
      if (isPanelDialog(node)) break;
      var cs = window.getComputedStyle(node);
      if (cs.display === 'none' || cs.visibility === 'hidden') break;
      var nr = cssRect(node, z);
      var npos = cs.position;
      var clips = (cs.overflowY === 'hidden' || cs.overflowY === 'auto' || cs.overflowY === 'scroll' || cs.overflowY === 'clip' ||
        cs.overflowX === 'hidden' || cs.overflowX === 'auto' || cs.overflowX === 'scroll' || cs.overflowX === 'clip');
      var isSheetBox = !clips && (npos === 'fixed' || npos === 'absolute') && nr.bottom > vh * 0.5;
      if (!isSheetBox && nr.bottom >= vh - 4) break;
      if (clips) extendOne(node, vh, nr.top, px);
      else if (isSheetBox) {
        if (full) { if (node.hasAttribute(PANEL_EXT)) restorePanelOne(node); }
        else if (spanPanelBoxTop(node, vh, px, z)) { el.__mjrSheetBox = node; }
        else {
          if (node.hasAttribute(PANEL_SPAN)) restorePanelOne(node);
          extendOne(node, vh, nr.top, px, false); el.__mjrSheetBox = node;
        }
      }
      node = parentOf(node);
      hops++;
    }
  }
  function restorePanelOne(el) {
    if (!el.hasAttribute(PANEL_ORIG_H)) return;
    el.style.height = el.getAttribute(PANEL_ORIG_H) || '';
    el.style.maxHeight = el.getAttribute(PANEL_ORIG_MAXH) || '';
    el.style.bottom = el.getAttribute(PANEL_ORIG_BOTTOM) || '';
    el.style.paddingBottom = el.getAttribute(PANEL_ORIG_PAD) || '';
    el.style.top = el.getAttribute(PANEL_ORIG_TOP) || '';
    el.removeAttribute(PANEL_ORIG_H);
    el.removeAttribute(PANEL_ORIG_MAXH);
    el.removeAttribute(PANEL_ORIG_BOTTOM);
    el.removeAttribute(PANEL_ORIG_PAD);
    el.removeAttribute(PANEL_ORIG_TOP);
    el.removeAttribute(PANEL_EXT);
    el.removeAttribute(PANEL_SPAN);
    el.removeAttribute(RELEASE_VOTES);
  }
  function restorePanelScroller(el) {
    restorePanelOne(el);
    el.__mjrSheetBox = null;
    el.__mjrLastTop = undefined;
    var node = parentOf(el);
    var hops = 0;
    while (node && node !== document.body && node !== document.documentElement && hops < 4) {
      if (!(node instanceof HTMLElement)) break;
      if (node.hasAttribute(PANEL_EXT)) restorePanelOne(node);
      node = parentOf(node);
      hops++;
    }
  }
  function findPanelScrollers(px, z) {
    var out = [];
    function consider(el) {
      if (!el || out.indexOf(el) !== -1) return;
      if (isPanelScroller(el, px, z)) out.push(el);
    }
    function considerLoose(el) {
      if (!el || out.indexOf(el) !== -1) return;
      if (isPanelScrollerLoose(el, px, z)) out.push(el);
    }
    var seeds = [];
    try { seeds = document.querySelectorAll('.engagement-panel-content-wrapper, ytm-engagement-panel'); } catch (e) {}
    for (var i = 0; i < seeds.length; i++) {
      considerLoose(seeds[i]);
      consider(seeds[i]);
      var node = parentOf(seeds[i]);
      var hops = 0;
      while (node && node !== document.documentElement && hops < 6) {
        consider(node);
        node = parentOf(node);
        hops++;
      }
    }
    var panels = [];
    try { panels = document.querySelectorAll('ytm-playlist-panel-renderer, ytm-playlist-panel-entry-point, ytm-miniplayer'); } catch (e2) {}
    for (var j = 0; j < panels.length; j++) {
      var n2 = parentOf(panels[j]);
      var h2 = 0;
      while (n2 && n2 !== document.documentElement && h2 < 6) {
        consider(n2);
        n2 = parentOf(n2);
        h2++;
      }
    }
    return out;
  }
  function drawerFromHit(el, px, z) {
    var node = el;
    var found = null;
    while (node && node !== document.documentElement) {
      if (node instanceof HTMLElement && isDrawerPanel(node, px, z)) found = node;
      node = parentOf(node);
    }
    return found;
  }
  function bgAlpha(cs) {
    var c = cs.backgroundColor || '';
    if (c === 'transparent') return 0;
    var i = c.indexOf('(');
    var j = c.indexOf(')');
    if (i < 0 || j < 0) return 0;
    var parts = c.substring(i + 1, j).split(',');
    if (parts.length > 3) return parseFloat(parts[3]) || 0;
    return 1;
  }
  // Every lifted bottom bar gets the liquid-glass treatment (iOS 26
  // style floating tab bar, the look Vidio's bottom bar has) instead
  // of a fully transparent background: a translucent tint plus
  // backdrop blur, floating as a rounded pill — on all sites, not
  // just YouTube/Vidio (user request 2026-12-01). YouTube keeps its
  // native backdrop blur but still gets the floating rounded card:
  // its own blur shows through the translucent tint. Bars that
  // already blur their own backdrop keep their native look
  // untouched (see the hasNativeGlass check in clearBarBackground).
  function isGlassBar(el) {
    return true;
  }
  function isYouTubeHost() {
    try {
      var host = window.location.hostname || '';
      return host.indexOf('youtube.com') >= 0 || host.indexOf('youtu.be') >= 0;
    } catch (e) {}
    return false;
  }
  function hasNativeGlass(el) {
    try {
      var cs = window.getComputedStyle(el);
      var bf = cs.backdropFilter || '';
      var wbf = cs.webkitBackdropFilter || '';
      if (bf !== '' && bf !== 'none') return true;
      if (wbf !== '' && wbf !== 'none') return true;
    } catch (e) {}
    return false;
  }
  function isDarkPage() {
    try {
      if (window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches) return true;
      if (document.documentElement && document.documentElement.hasAttribute('dark')) return true;
    } catch (e) {}
    return false;
  }
  // Dark sites stay dark even in light system mode (Vidio's page is
  // black): read the bar's own background luminance before painting
  // over it. Returns true for dark, false for light, null for unknown
  // (fully transparent background) so the caller falls back.
  function barIsDark(cs) {
    var c = cs.backgroundColor || '';
    var i = c.indexOf('(');
    var j = c.indexOf(')');
    if (i < 0 || j < 0) return null;
    var parts = c.substring(i + 1, j).split(',');
    if (parts.length < 3) return null;
    if (parts.length > 3 && (parseFloat(parts[3]) || 0) <= 0) return null;
    var r = parseFloat(parts[0]) || 0;
    var g = parseFloat(parts[1]) || 0;
    var b = parseFloat(parts[2]) || 0;
    var lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    return lum < 128;
  }
  function applyGlassBar(el, dark) {
    if (el.hasAttribute(ORIG_GLASS)) return;
    el.setAttribute(ORIG_BG, el.style.background || '');
    el.setAttribute(ORIG_SHADOW, el.style.boxShadow || '');
    el.setAttribute(ORIG_BF, el.style.backdropFilter || '');
    el.setAttribute(ORIG_WBF, el.style.webkitBackdropFilter || '');
    el.setAttribute(ORIG_BORDER, el.style.borderTop || '');
    el.setAttribute(ORIG_RADIUS, el.style.borderRadius || '');
    el.setAttribute(ORIG_LEFT, el.style.left || '');
    el.setAttribute(ORIG_RIGHT, el.style.right || '');
    el.setAttribute(ORIG_WIDTH, el.style.width || '');
    el.setAttribute(ORIG_GLASS, '1');
    el.style.background = dark ? 'rgba(28,28,30,0.55)' : 'rgba(255,255,255,0.55)';
    el.style.backdropFilter = 'blur(22px) saturate(180%)';
    el.style.webkitBackdropFilter = 'blur(22px) saturate(180%)';
    el.style.boxShadow = '0 -0.5px 0 rgba(127,127,127,0.35), 0 10px 30px rgba(0,0,0,0.14)';
    el.style.borderTop = 'none';
    el.style.borderRadius = '24px';
    // Full-width bars float as an inset pill; a narrower centered
    // bar keeps its own width and just gains the glass fill, so it
    // is not stretched across the screen.
    var spanW = el.getBoundingClientRect().width / zoom();
    if (spanW >= window.innerWidth * 0.85) {
      el.style.left = '10px';
      el.style.right = '10px';
      el.style.width = 'auto';
    }
    log('glass bar ' + describe(el));
  }
  // The white band behind a lifted bar is the bar's own opaque
  // background (or a full-width inner layer's). Clear it so the page
  // shows through behind the icons, like the floating glass pill.
  // Small descendants (badges, icon buttons) keep their backgrounds:
  // only layers spanning the bar are cleared. Originals are saved per
  // element so restore() puts them back.
  function clearBarBackground(el, z) {
    if (el.hasAttribute(ORIG_BG) || el.hasAttribute('data-mjr-bg-cleared')) return;
    var cs0 = window.getComputedStyle(el);
    var dark0 = barIsDark(cs0);
    if (dark0 === null) dark0 = isDarkPage();
    // Dialog panels are lifted for their buttons, not restyled:
    // a modal keeps its own look; only real bottom bars go glass.
    var glass = isGlassBar(el) && !el.hasAttribute(LIFT_KIND_DIALOG) && (!hasNativeGlass(el) || isYouTubeHost());
    if (glass) applyGlassBar(el, dark0);
    else if (isGlassBar(el)) log('native glass kept ' + describe(el));
    var barRect = cssRect(el, z);
    var targets = [el];
    var all = el.querySelectorAll('*');
    for (var i = 0; i < all.length; i++) {
      var c = all[i];
      var cs = window.getComputedStyle(c);
      if (bgAlpha(cs) <= 0) continue;
      var r = cssRect(c, z);
      if (r.width >= barRect.width * 0.85 && r.height >= barRect.height * 0.5) targets.push(c);
    }
    // Glass bars keep their own glass fill: only the inner full-span
    // layers go transparent so the blur shows through.
    var start = glass ? 1 : 0;
    for (var j = start; j < targets.length; j++) {
      var t = targets[j];
      t.setAttribute(ORIG_BG, t.style.background || '');
      t.setAttribute(ORIG_SHADOW, t.style.boxShadow || '');
      if (t.style.background !== 'transparent') t.style.background = 'transparent';
      if (t.style.boxShadow !== 'none') t.style.boxShadow = 'none';
    }
    el.setAttribute('data-mjr-bg-cleared', '1');
    if (!glass) log('transparent bg ' + describe(el));
  }
  // iOS 26 style tab items: semibold labels (inherited into shadow
  // content) and a glass pill behind the active item. Only bars that
  // received the glass treatment get it. Item tags vary per site (YouTube's renderer, a tab
  // role, or plain row children with short labels), so fall back
  // through all three. Re-applied every lift pass so tab switches
  // restyle.
  function pivotCandidates(el) {
    var items = el.querySelectorAll('ytm-pivot-bar-item-renderer');
    if (items.length > 0) return items;
    items = el.querySelectorAll('[role="tab"]');
    if (items.length > 0) return items;
    var pool = [];
    var kids = el.children;
    for (var i = 0; i < kids.length; i++) pool.push(kids[i]);
    if (pool.length === 1 && pool[0].children.length > 1) {
      pool = [];
      var gc = kids[0].children;
      for (var j = 0; j < gc.length; j++) pool.push(gc[j]);
    }
    var out = [];
    for (var k = 0; k < pool.length; k++) {
      var c = pool[k];
      var r = c.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) continue;
      var t = (c.textContent || '').split(' ').join('').trim();
      if (t.length === 0 || t.length > 20) continue;
      out.push(c);
    }
    return out;
  }
  function stylePivotItems(el) {
    if (!el.hasAttribute(ORIG_GLASS)) return;
    var list = Array.prototype.slice.call(pivotCandidates(el));
    var selfTag = (el.tagName || '').toLowerCase();
    if (selfTag.indexOf('pivot-bar-item') >= 0 && list.indexOf(el) < 0) list.unshift(el);
    for (var k = 0; k < list.length; k++) {
      var it = list[k];
      var cn = it.className;
      var cls = (typeof cn === 'string') ? cn : '';
      var active = it.hasAttribute('active') || it.getAttribute('aria-selected') === 'true' || it.getAttribute('aria-current') === 'true' || cls.indexOf('active') >= 0 || cls.indexOf('selected') >= 0;
      var targetBg = active ? 'rgba(127, 127, 127, 0.22)' : 'transparent';
      // Save originals ONCE (audit M3): without the marker guard,
      // every re-pass would save the styled values as "originals"
      // and restore() could never put the site's own look back.
      // Background: prefer ORIG_BG when clearBarBackground already
      // saved the pre-clear value — it is the true original.
      if (!it.hasAttribute(ORIG_PIVOT)) {
        it.setAttribute(ORIG_PIVOT_FW, it.style.fontWeight || '');
        it.setAttribute(ORIG_PIVOT_RADIUS, it.style.borderRadius || '');
        it.setAttribute(ORIG_PIVOT_BG, it.hasAttribute(ORIG_BG) ? (it.getAttribute(ORIG_BG) || '') : (it.style.background || ''));
        it.setAttribute(ORIG_PIVOT, '1');
      }
      if (it.style.fontWeight !== '600') it.style.fontWeight = '600';
      if (it.style.borderRadius !== '999px') it.style.borderRadius = '999px';
      if (it.style.background !== targetBg) it.style.background = targetBg;
    }
  }
  function restorePivotOne(it) {
    it.style.fontWeight = it.getAttribute(ORIG_PIVOT_FW) || '';
    it.style.borderRadius = it.getAttribute(ORIG_PIVOT_RADIUS) || '';
    it.style.background = it.getAttribute(ORIG_PIVOT_BG) || '';
    it.removeAttribute(ORIG_PIVOT);
    it.removeAttribute(ORIG_PIVOT_FW);
    it.removeAttribute(ORIG_PIVOT_RADIUS);
    it.removeAttribute(ORIG_PIVOT_BG);
  }
  function restoreBgOne(t) {
    t.style.background = t.getAttribute(ORIG_BG) || '';
    t.style.boxShadow = t.getAttribute(ORIG_SHADOW) || '';
    t.removeAttribute(ORIG_BG);
    t.removeAttribute(ORIG_SHADOW);
  }
  function restoreGlass(el) {
    if (!el.hasAttribute(ORIG_GLASS)) return;
    el.style.backdropFilter = el.getAttribute(ORIG_BF) || '';
    el.style.webkitBackdropFilter = el.getAttribute(ORIG_WBF) || '';
    el.style.borderTop = el.getAttribute(ORIG_BORDER) || '';
    el.style.borderRadius = el.getAttribute(ORIG_RADIUS) || '';
    el.style.left = el.getAttribute(ORIG_LEFT) || '';
    el.style.right = el.getAttribute(ORIG_RIGHT) || '';
    el.style.width = el.getAttribute(ORIG_WIDTH) || '';
    el.removeAttribute(ORIG_GLASS);
    el.removeAttribute(ORIG_BF);
    el.removeAttribute(ORIG_WBF);
    el.removeAttribute(ORIG_BORDER);
    el.removeAttribute(ORIG_RADIUS);
    el.removeAttribute(ORIG_LEFT);
    el.removeAttribute(ORIG_RIGHT);
    el.removeAttribute(ORIG_WIDTH);
  }
  function restore(el) {
    el.style.bottom = el.getAttribute(ORIG_BOTTOM) || '';
    el.style.transform = el.getAttribute(ORIG_TRANSFORM) || '';
    if (el.hasAttribute(ORIG_TOP)) el.style.top = el.getAttribute(ORIG_TOP) || '';
    if (el.hasAttribute(ORIG_TRANSLATE)) el.style.setProperty('translate', el.getAttribute(ORIG_TRANSLATE) || '');
    if (el.hasAttribute(ORIG_TRANSITION)) el.style.setProperty('transition', el.getAttribute(ORIG_TRANSITION) || '');
    el.removeAttribute(LIFT_PX);
    el.removeAttribute(LIFT_BOTTOM);
    el.removeAttribute(LIFT_KIND_DIALOG);
    el.removeAttribute(LIFT_KIND_SHEET);
    el.removeAttribute(DEAD_PX);
    el.removeAttribute(RELEASE_VOTES);
    el.removeAttribute(ORIG_BOTTOM);
    el.removeAttribute(ORIG_TRANSFORM);
    el.removeAttribute(ORIG_TRANSLATE);
    el.removeAttribute(ORIG_TOP);
    el.removeAttribute(ORIG_TRANSITION);
    el.removeAttribute(NAT_CB);
    el.removeAttribute('data-mjr-bg-cleared');
    el.removeAttribute(COVERED);
    el.removeAttribute(APPLIED_TRANSFORM_ATTR);
    el.removeAttribute('data-mjr-moved');
    var cleared = el.querySelectorAll('[' + ORIG_BG + ']');
    for (var i = 0; i < cleared.length; i++) restoreBgOne(cleared[i]);
    if (el.hasAttribute(ORIG_BG)) restoreBgOne(el);
    restoreGlass(el);
    // Pivot items last: their saved background is the true original
    // (possibly via ORIG_BG), so it must win over the bg restore.
    var pivoted = el.querySelectorAll('[' + ORIG_PIVOT + ']');
    for (var p = 0; p < pivoted.length; p++) restorePivotOne(pivoted[p]);
    if (el.hasAttribute(ORIG_PIVOT)) restorePivotOne(el);
  }
  // Bottom of the bar's visible content + button anchor, from ONE
  // descendant scan (audit M8): visibleContentBottom and
  // anchorTopForButtons used to each run querySelectorAll('*') +
  // getComputedStyle per element, so one bar cost 2-3 full scans
  // per pass. contentGeometry scans once, collects the visible
  // rows, and derives both answers; the result is memoized for
  // the current apply() pass. Rect is checked before computed
  // style: zero-size subtrees skip the style recalc entirely, and
  // the visible set is identical (display:none yields a zero rect).
  function contentGeometry(el, z) {
    var memo = vcbMemo.get(el);
    if (memo && memo.z === z) return memo.geom;
    var maxBottom = -Infinity;
    var rows = [];
    var all = el.querySelectorAll('*');
    for (var i = 0; i < all.length; i++) {
      var c = all[i];
      var r = cssRect(c, z);
      if (r.height <= 0 || r.width <= 0) continue;
      var cs = window.getComputedStyle(c);
      if (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0') continue;
      if (r.bottom > maxBottom) maxBottom = r.bottom;
      rows.push(r);
    }
    var geom = { bottom: maxBottom, rows: rows };
    vcbMemo.set(el, { z: z, geom: geom });
    return geom;
  }
  function visibleContentBottom(el, z) {
    return contentGeometry(el, z).bottom;
  }
  // Top edge the floating buttons hug. A lifted element can be a
  // tall bottom container (nav + mini-player/playlist slot) whose
  // content top sits far above the navigation strip itself — anchoring
  // on that top parked the buttons mid-screen (v1.0.59, clearance
  // pinned at the 150pt cap). Anchor instead on the bottom-most row:
  // the highest top among short (<=90px) visible descendants that
  // reach the content bottom — the nav items themselves. Fall back to
  // the top of the bottom 110px band, then to the element's own top.
  function anchorTopForButtons(el, z, tr) {
    var geom = contentGeometry(el, z);
    var cb = geom.bottom;
    if (cb === -Infinity) return tr.top;
    var best = Infinity;
    var bandTop = Infinity;
    for (var i = 0; i < geom.rows.length; i++) {
      var r = geom.rows[i];
      if (r.bottom >= cb - 110 && r.top < bandTop) bandTop = r.top;
      if (r.bottom < cb - 4) continue;
      if (r.height > 90) continue;
      if (r.top < best) best = r.top;
    }
    if (best !== Infinity) return best;
    if (bandTop !== Infinity) return bandTop;
    return tr.top;
  }
  // Effective lift for a bar/sheet: the bar's visible content ends
  // 24px above the pill top, derived from the REAL pill top planted
  // by native (window.__mjrPillTop) instead of the overlap-derived
  // px, which reads ~14px low (the bottom safe-area inset) — the old
  // px+16 formula left only ~2px of margin and label bottoms grazed
  // the pill (v1.0.58 on-device report). The fallback keeps the same
  // 24px effective margin when the pill top has not landed yet on a
  // fresh document.
  // Visual-viewport compensation: while iOS rubber-banding shifts
  // the visual viewport, fixed bottom bars ride with it even though
  // their computed bottom never changes. Compensate by the SIGNED
  // overshoot of the visual viewport's bottom edge past the layout
  // viewport's, measured after lift()'s reset/measure cycle so it
  // can never poison the dead-tail or moved measurements. The sign
  // matters: a positive shift (toolbar collapse / bottom overscroll)
  // pushes the bar down, a negative one (top rubber-band) pulls it
  // up. Keyboard-open behaviour (visual viewport shrinks) is
  // unproven on device — verify it before treating it as settled.
  function vvBottomOffset(z) {
    if (!window.visualViewport) return 0;
    var vv = window.visualViewport;
    var shift = (vv.offsetTop + vv.height) - window.innerHeight;
    if (!isFinite(shift)) return 0;
    return shift / z;
  }
  function buildLiftedTransform(origTransform, eff, moved, z) {
    var base = moved ? origTransform : (origTransform + ' translateY(' + (-eff) + 'px)');
    var vvShift = vvBottomOffset(z);
    if (Math.abs(vvShift) > 0.5) {
      return (base + ' translate3d(0,' + vvShift.toFixed(1) + 'px,0)').trim();
    }
    return base;
  }
  // Write the transform only when the exact string we last applied
  // differs: reading el.style.transform back is unreliable because
  // the browser normalizes the serialization (units, spacing).
  function applyTransformIfChanged(el, nextTransform) {
    if (!el) return;
    var prevApplied = el.getAttribute(APPLIED_TRANSFORM_ATTR);
    if (prevApplied === nextTransform) return;
    el.style.transform = nextTransform;
    el.setAttribute(APPLIED_TRANSFORM_ATTR, nextTransform);
  }
  function liftEff(px, dead, z) {
    var vh = window.innerHeight;
    if (typeof window.__mjrPillTop === 'number' && window.__mjrPillTop > 0) {
      return Math.max(0, (vh - (window.__mjrPillTop / z)) - dead + 24);
    }
    return Math.max(0, px + 38 - dead);
  }
  // v1.2.60: pin dari PENGUKURAN ALAMI. liftEff lama mengasumsikan
  // tepi bawah isi bar = bawah viewport, sehingga bar yang naturalnya
  // sudah tinggi (top-anchored seperti pivot YouTube, atau kegeser
  // halaman ke atas) diangkat berlebih dan melayang di tengah layar
  // (video 03:54 WIT), dan penahan scroll membekukan nilai basi
  // selama slide halaman. Di sini eff dihitung dari tepi bawah ISI
  // ALAMI (sesudah reset ke original + netralisasi geseran
  // `translate` halaman) ke target 24px di atas pil — bar yang sudah
  // pas tidak diangkat (eff=0), bar yang kegeser ke bawah
  // terkompensasi otomatis karena cb-nya memang di bawah. Penahan
  // hanya bila posisi alami STABIL. Pin diverifikasi: bottom ditulis
  // lalu diukur; kalau tidak bergerak (top-anchored) angkat via
  // transform; kalau masih tidak bergerak pecahkan over-constraint
  // (top:auto) supaya bottom menjadi efektif.
  // v1.2.61: tulis transform pin dengan prioritas !important (paralel
  // dengan applyTransformIfChanged yang tanpa prioritas). Berbagi
  // APPLIED_TRANSFORM_ATTR: string yang sama berarti nilai yang
  // sama, prioritas tidak mengubah hasil render-nya.
  function applyPinTransformIfChanged(el, nextTransform) {
    if (!el) return;
    var prevApplied = el.getAttribute(APPLIED_TRANSFORM_ATTR);
    if (prevApplied === nextTransform) return;
    el.style.setProperty('transform', nextTransform, 'important');
    el.setAttribute(APPLIED_TRANSFORM_ATTR, nextTransform);
  }
  // Tanda node bar yang lepas (re-render halaman mengganti node):
  // tag + maksimal 3 class pertama. Tanpa class dan tanpa tag
  // custom (tanda '-'), tidak ada tanda yang aman — kembalikan ''.
  function barSignature(el) {
    if (!el || !el.tagName) return '';
    var tag = el.tagName.toLowerCase();
    var cls = [];
    if (el.classList) {
      for (var i = 0; i < el.classList.length && cls.length < 3; i++) cls.push(el.classList[i]);
    }
    if (!cls.length && tag.indexOf('-') === -1) return '';
    var sel = tag;
    for (var j = 0; j < cls.length; j++) {
      var c = cls[j];
      if (!c) continue;
      try { sel += '.' + ((window.CSS && CSS.escape) ? CSS.escape(c) : c.replace(/([^a-zA-Z0-9_-])/g, '\\$1')); } catch (e) { sel += '.' + c; }
    }
    return sel;
  }
  function rememberLostBar(el) {
    var sel = barSignature(el);
    if (!sel) return;
    for (var i = 0; i < lostBarSigs.length; i++) {
      if (lostBarSigs[i].sel === sel) { lostBarSigs[i].until = Date.now() + 60000; return; }
    }
    if (lostBarSigs.length >= 8) lostBarSigs.shift();
    lostBarSigs.push({ sel: sel, until: Date.now() + 60000 });
  }
  // Cari node pengganti bar yang lepas: discovery utama hanya
  // hit-test di titik bawah viewport, sehingga node pengganti yang
  // naturalnya mengambang tinggi tidak pernah ditemukan. Scan ini
  // hanya untuk tanda yang diingat (maks 8, kedaluwarsa 60 dtk),
  // hanya elemen fixed/sticky yang kelihatan dan seukuran bar —
  // tombol statis dalam alur halaman (kasus Vidio) tidak kena.
  function scanLostBars(px, z) {
    if (!lostBarSigs.length) return;
    var now = Date.now();
    var vh = window.innerHeight;
    for (var s = lostBarSigs.length - 1; s >= 0; s--) {
      var sig = lostBarSigs[s];
      if (sig.until < now) { lostBarSigs.splice(s, 1); continue; }
      var found = null;
      var cands;
      try { cands = document.querySelectorAll(sig.sel); } catch (e) { lostBarSigs.splice(s, 1); continue; }
      for (var i = 0; i < cands.length; i++) {
        var el = cands[i];
        if (!el.isConnected || lifted.indexOf(el) !== -1) continue;
        if (el.hasAttribute(COVERED) || el.hasAttribute(LIFT_KIND_DIALOG) || el.hasAttribute(LIFT_KIND_SHEET)) continue;
        var cs = window.getComputedStyle(el);
        if (cs.display === 'none' || cs.visibility === 'hidden') continue;
        if (cs.position !== 'fixed' && cs.position !== 'sticky') continue;
        var r = cssRect(el, z);
        if (r.height < 16 || r.height > vh * 0.45 || r.width < 40) continue;
        if (r.bottom <= 0 || r.top >= vh) continue;
        if (visibleContentBottom(el, z) === -Infinity) continue;
        found = el; break;
      }
      if (found) {
        lostBarSigs.splice(s, 1);
        var sheet = isBottomSheet(found, px, z);
        lifted.push(found);
        if (sheet) { found.setAttribute(LIFT_KIND_SHEET, '1'); liftSheet(found, px, z); }
        else { var eff = lift(found, px, z); log('liftReplaced ' + describe(found) + ' px=' + px + ' eff=' + eff); }
      }
    }
  }
  // Kunci ulang bar yang diangkat saat window scroll: tulisan
  // halaman per-scroll bisa menggeser bar antar-pass apply()
  // (throttle 350ms). Hanya bar yang rect-nya benar-benar bergerak
  // >2px yang di-lift ulang; sisanya satu baca rect per bar.
  function relockKeptBars() {
    if (!lifted || !lifted.length) return;
    var px = window.__mjrChromeBottom || 0;
    var z = zoom();
    for (var i = 0; i < lifted.length; i++) {
      var el = lifted[i];
      if (!el || !el.isConnected) continue;
      if (el.hasAttribute(LIFT_KIND_DIALOG) || el.hasAttribute(LIFT_KIND_SHEET) || el.hasAttribute(COVERED)) continue;
      var want = parseFloat(el.getAttribute(LIFT_BOTTOM) || 'NaN');
      if (isNaN(want)) continue;
      var nowB = cssRect(el, z).bottom;
      if (Math.abs(nowB - want) > 2) lift(el, px, z);
    }
  }
  var scrollRelockRafId = null;
  function scheduleScrollRelock() {
    if (scrollRelockRafId !== null) return;
    scrollRelockRafId = requestAnimationFrame(function () {
      scrollRelockRafId = null;
      try { relockKeptBars(); } catch (e) {}
    });
  }
  // v1.2.61: POSITION LOCK. v1.2.60 membuktikan pin BISA menahan
  // (log 06:12 WIT: rect tepat 24px di atas pil) tapi bar tetap
  // melayang/hilang di video: posisi alami pivot YouTube itu
  // scroll-linked ratusan px (cb alami 2297 di scroll dalam), dan
  // lift lama hanya mendorong KE ATAS (eff>=0) — bar yang naturalnya
  // sudah DI ATAS target dibiarkan mengambang, dan tulisan halaman
  // per-scroll (translate/transform) mengalahkan pin antar-pass
  // (throttle 350ms). Di sini: (1) pin DUA ARAH — eff = cb-target
  // boleh negatif, bar yang terlalu tinggi DITARIK TURUN ke target;
  // (2) pin ditulis !important supaya menang atas tulisan halaman,
  // diverifikasi lewat posisi pendaratan (bukan arah gerak), dengan
  // fallback transform lalu top:auto; (3) geseran `translate`
  // halaman tetap dinetralkan; (4) relock per-frame saat scroll
  // (scheduleScrollRelock) + scan node pengganti (scanLostBars)
  // menutup celah antar-pass dan re-render. Berlaku umum, bukan
  // patch per situs; sheet/dialog tidak disentuh jalur ini.
  // v1.2.63: pin UMPAN-BALIK dari rect yang dirender. Posisi
  // natural bar fixed bottom:0 HANYUT seiring scroll di web view
  // ini: containing block-nya 825,57px (bukan 743) dan tepi
  // atasnya bergeser scrollY/9 terhadap viewport, jadi bawah
  // kotak natural = 825,57 + scrollY/9 (GEO 15:29 WIT: wY=6169
  // -> 1511, wY=12269 -> 2189, slope 1/9 persis; natural computed
  // top=769,57px bottom=0px, tanpa tulisan inline YouTube).
  // SEMUA eff yang diukur dari posisi natural (reset + cb, s.d.
  // v1.2.62, termasuk cap cb di bawah kotak) mewarisi hanyut itu
  // dan lift-px tumbuh selamanya. Di sini tidak ada reset dan
  // tidak ada ukur cb untuk eff: pin baru = pin lama + selisih
  // rect sekarang ke target. Rect adalah kebenaran render saat
  // ini, jadi tulisan halaman antar-pass, slide, dan hanyut CB
  // langsung dikoreksi pass berikutnya. Dua arah dipertahankan
  // (delta negatif = tarik turun, delta besar = angkat jauh),
  // begitu juga verifikasi pendaratan + fallback transform dan
  // top:auto, kunci translate/transisi, dan kompensasi vv.
  // v1.2.61: tulis transform pin dengan prioritas !important (paralel
  // dengan applyTransformIfChanged yang tanpa prioritas). Berbagi
  // APPLIED_TRANSFORM_ATTR: string yang sama berarti nilai yang
  // sama, prioritas tidak mengubah hasil render-nya.
  function lift(el, px, z) {
    if (!el.hasAttribute(ORIG_BOTTOM)) el.setAttribute(ORIG_BOTTOM, el.style.bottom || '');
    if (!el.hasAttribute(ORIG_TRANSFORM)) el.setAttribute(ORIG_TRANSFORM, el.style.transform || '');
    if (!el.hasAttribute(ORIG_TRANSLATE)) el.setAttribute(ORIG_TRANSLATE, el.style.getPropertyValue('translate') || '');
    if (!el.hasAttribute(ORIG_TOP)) el.setAttribute(ORIG_TOP, el.style.top || '');
    if (!el.hasAttribute(ORIG_TRANSITION)) el.setAttribute(ORIG_TRANSITION, el.style.getPropertyValue('transition') || '');
    var origBottom = el.getAttribute(ORIG_BOTTOM) || '';
    var origTransform = el.getAttribute(ORIG_TRANSFORM) || '';
    var origTranslate = el.getAttribute(ORIG_TRANSLATE) || '';
    var origTop = el.getAttribute(ORIG_TOP) || '';
    var origTransition = el.getAttribute(ORIG_TRANSITION) || '';
    if (!isFinite(z) || z <= 0) z = 1;
    // Tanpa reset: geseran `translate` halaman tetap dinetralkan
    // (bagian dari pin), tapi bottom/transform/top dibiarkan apa
    // adanya supaya rect yang dibaca adalah posisi terpin saat ini.
    el.style.setProperty('translate', 'none', 'important');
    // Kunci transisi selama bar diangkat: transisi halaman (slide
    // YouTube) membuat tiap penulisan ulang pin meluncur perlahan
    // (±15px jitter) alih-alih menempel, dan merusak verifikasi
    // pendaratan. Dikembalikan utuh oleh restore().
    el.style.setProperty('transition', 'none', 'important');
    // Re-assert on every pass: pages rewrite a bar's inline styles
    // between passes (SPA re-renders, hide-on-scroll transforms),
    // and returning early would leave the page's rewrite in place.
    clearBarBackground(el, z);
    stylePivotItems(el);
    // Pin yang sedang dipakai browser untuk `bottom` (px mentah).
    // Bar yang belum pernah dipin membaca bottom stylesheet-nya
    // (0 untuk bottom:0); bar top-anchored membaca 'auto' -> pakai
    // nilai terakhir yang kita tulis, lalu 0.
    var pinCur = parseFloat(window.getComputedStyle(el).bottom);
    if (!isFinite(pinCur)) {
      var lp = parseFloat(el.getAttribute(LIFT_PX) || 'NaN');
      pinCur = isFinite(lp) ? lp : 0;
    }
    var rCur = cssRect(el, z);
    if (!isFinite(rCur.bottom) || rCur.height <= 0 || rCur.width <= 0) {
      // Rect sesaat tidak valid (node lepas / zero-size / NaN):
      // jangan tulis pin dari angka sampah — pertahankan pin lama
      // dan biarkan pass berikutnya (rect valid) yang mengoreksi.
      // LIFT_BOTTOM tidak ditimpa supaya relock tidak mengejar
      // nilai basi.
      el.setAttribute(LIFT_PX, String(pinCur));
      vcbMemo.delete(el);
      return pinCur;
    }
    var vh = window.innerHeight;
    var target;
    if (typeof window.__mjrPillTop === 'number' && window.__mjrPillTop > 0) target = (window.__mjrPillTop / z) - 24;
    else target = vh - px - 38;
    var delta = rCur.bottom - target;
    // cssRect membagi rect dengan z, bottom mentah tidak: kalikan
    // delta dengan z supaya pin mentah menggerakkan rect sebesar
    // delta (z=1 di perangkat: identik dengan rumus lama).
    var pin = pinCur + delta * z;
    if (!isFinite(pin)) pin = pinCur;
    el.setAttribute(LIFT_PX, String(pin));
    if (Math.abs(delta) <= 0.5) {
      // Sudah di target: pin dibiarkan, kunci slide saja. `moved`
      // dipertahankan (bar terpin tetap butuh kompensasi vv).
      el.style.setProperty('translate', 'none', 'important');
    } else {
      // Pin !important: harus menang atas tulisan inline halaman
      // per-scroll. Verifikasi lewat posisi pendaratan absolut
      // (toleransi 4px): rect harus mendarat tepat di target —
      // pin tarik-turun menggerakkan bar ke BAWAH, kebalikan dari
      // lift biasa.
      var want = target;
      el.style.setProperty('bottom', pin + 'px', 'important');
      var after = cssRect(el, z).bottom;
      var landed = Math.abs(after - want) <= 4;
      el.setAttribute('data-mjr-moved', landed ? '1' : '0');
      if (!landed) {
        // bottom diabaikan (bar top-anchored / top !important
        // halaman): angkat/turun via transform. Besaran yang sama
        // (pin) adalah pergeseran absolut dari posisi natural,
        // karena pin lama sudah termasuk dalam rect sekarang.
        // moved=0 di sini supaya vv-sync membangun ulang
        // translateY(-pin) + vvShift, bukan menghapusnya.
        var nextTransform = buildLiftedTransform(origTransform, pin, false, z);
        applyPinTransformIfChanged(el, nextTransform);
        after = cssRect(el, z).bottom;
        landed = Math.abs(after - want) <= 4;
        el.setAttribute('data-mjr-moved', '0');
        if (!landed) {
          // Masih tidak bergerak: pecahkan over-constraint
          // (top+bottom+height) supaya bottom menjadi efektif.
          el.style.setProperty('top', 'auto', 'important');
          applyPinTransformIfChanged(el, origTransform);
          after = cssRect(el, z).bottom;
          landed = Math.abs(after - want) <= 4;
          el.setAttribute('data-mjr-moved', landed ? '1' : '0');
          if (!landed) {
            // Tidak bisa digerakkan lewat kanal mana pun: pakai
            // fallback transform supaya minimal tidak lebih buruk.
            var fb = buildLiftedTransform(origTransform, pin, false, z);
            applyPinTransformIfChanged(el, fb);
            el.setAttribute('data-mjr-moved', '0');
          }
        }
      }
    }
    el.setAttribute(LIFT_BOTTOM, String(cssRect(el, z).bottom));
    // Hapus memo geometri di akhir pass: anchorTopForButtons di
    // ekor apply() harus memindai geometri SESUDAH pin, bukan
    // geometri basi sebelum bar digeser (parkir 07:50 WIT).
    vcbMemo.delete(el);
    return pin;
  }
  // Sheet lift: position only, no background clearing and no pivot
  // styling, so a bottom sheet keeps its opaque background and its
  // own look while its bottom edge (and buttons) clear the pill.
  // No dead-space subtraction: sheet content reaches the bottom
  // edge by design, so the full chrome height applies.
  function liftSheet(el, px, z) {
    // v1.2.52: kotak panel yang sudah direntangkan penuh (PANEL_SPAN)
    // tidak boleh diangkat/digeser lagi oleh jalur sheet — penulisan
    // bottom/transform lift tiap pass akan memendekkan atau menggeser
    // panel yang baru di-span (bukti perangkat: bottom:158px menahan
    // panel di 635 padahal span menuntut sampai pil).
    if (el.hasAttribute && el.hasAttribute(PANEL_SPAN)) {
      if (el.hasAttribute(ORIG_BOTTOM)) el.style.bottom = el.getAttribute(ORIG_BOTTOM) || '';
      if (el.hasAttribute(ORIG_TRANSFORM)) el.style.transform = el.getAttribute(ORIG_TRANSFORM) || '';
      return 0;
    }
    if (!el.hasAttribute(ORIG_BOTTOM)) el.setAttribute(ORIG_BOTTOM, el.style.bottom || '');
    if (!el.hasAttribute(ORIG_TRANSFORM)) el.setAttribute(ORIG_TRANSFORM, el.style.transform || '');
    // Sheets carry a dead tail below their lowest content: the
    // inspection sheet's bottom padding is 18px plus the 83px
    // safe-area inset, 101px of empty card under the Cancel button.
    // Lifting the whole element by px+8 floats the buttons far above
    // the pill (screenshot 23:18). Subtract the dead space like
    // lift() does, so only the content is raised clear of the pill.
    // Same fresh-measurement rule as lift(): never cache the dead
    // tail (see lift). Reset to natural first for the same reason.
    el.style.bottom = el.getAttribute(ORIG_BOTTOM) || '';
    el.style.transform = el.getAttribute(ORIG_TRANSFORM) || '';
    var dead = 0;
    var r0 = cssRect(el, z);
    var cb = visibleContentBottom(el, z);
    if (cb > -Infinity) dead = Math.max(0, r0.bottom - cb);
    var eff = liftEff(px, dead, z);
    var prevPx = el.getAttribute(LIFT_PX);
    var prevBottom = el.getAttribute(LIFT_BOTTOM);
    // Same scroll hold as lift(): the native chrome height jitters
    // between layout passes while scrolling; hold the applied lift
    // unless the new value moved a lot, and adopt the settled value
    // at rest.
    if (prevPx !== null && (Date.now() - lastScrollAt) < 500) {
      var prevEff = parseFloat(prevPx);
      if (Math.abs(eff - prevEff) <= 16) eff = prevEff;
    }
    // No early return: same re-assert-every-pass rule as lift().
    el.setAttribute(LIFT_PX, String(eff));
    var origBottom = el.getAttribute(ORIG_BOTTOM) || '';
    var origTransform = el.getAttribute(ORIG_TRANSFORM) || '';
    if (eff > 0) {
      el.style.bottom = origBottom;
      el.style.transform = origTransform;
      var before = el.getBoundingClientRect().bottom;
      el.style.bottom = eff + 'px';
      var moved = (before - el.getBoundingClientRect().bottom) > 3;
      el.style.transform = moved ? origTransform : (origTransform + ' translateY(' + (-eff) + 'px)');
    } else {
      el.style.bottom = origBottom;
      el.style.transform = origTransform;
    }
    el.setAttribute(LIFT_BOTTOM, String(cssRect(el, z).bottom));
    return eff;
  }
  // A bar that fails validation on one pass is not released right
  // away: view transitions briefly hide it or move it, and an instant
  // release drops the lift and re-captures it a pass later with a
  // fresh dead measurement — a visible jump (the 22:42:27 release in
  // the log). Two consecutive failing passes means it really left
  // the bottom zone.
  function voteToRelease(el) {
    var v = parseInt(el.getAttribute(RELEASE_VOTES) || '0', 10) + 1;
    if (v >= 2) { el.removeAttribute(RELEASE_VOTES); return true; }
    el.setAttribute(RELEASE_VOTES, String(v));
    return false;
  }
  // v1.2.4: the floating pill's clearance as body padding-bottom.
  // The native scroll view no longer carries a bottom contentInset
  // (it truncated WebKit's sticky range: a sticky header stuck only
  // to the content-based scroll limit while the inset let the page
  // scroll past it — inspection header froze at scrollY 211). The
  // clearance that lets the last row scroll above the pill lives
  // here instead, on every site: body padding extends the content
  // itself, so the sticky range grows with it. The value mirrors
  // liftEff with no dead tail, so page content ends 24px above the
  // pill top, the same margin the lifted bars get. Gated on the
  // planted pill top: with no pill (Mac, or the pill sitting below
  // the page area) the padding stays at the page's own value. The
  // page's original padding is saved once (attribute, like the
  // drawer pad) and every pass recomputes from it, so re-asserts
  // never accumulate and SPA rewrites are healed on the next pass.
  function applyBodyPad(z) {
    try {
      var body = document.body;
      if (!body) return;
      if (!(z > 0)) z = 1;
      var pillTop = window.__mjrPillTop;
      var eff = 0;
      if (typeof pillTop === 'number' && pillTop > 0) {
        eff = Math.max(0, (window.innerHeight - (pillTop / z)) + 24);
      } else {
        // v1.2.5: pill top tidak pernah ditanam native di perangkat
        // (BODY-PAD di log: pillTop=0, chromeBottom=120) sehingga
        // cabang di atas selalu 0 dan padding tidak pernah ditambah.
        // Fallback = rumus liftEff: chromeBottom + 38, margin 24px
        // yang sama di atas pil (pillTop = vh - px - 14).
        var cb = window.__mjrChromeBottom || 0;
        eff = Math.max(0, cb + 38);
      }
      var origAttr = body.getAttribute(BODY_PAD_ATTR);
      var orig = 0;
      if (origAttr === null) {
        var csb = window.getComputedStyle(body);
        orig = parseFloat(csb.paddingBottom) || 0;
        body.setAttribute(BODY_PAD_ATTR, String(orig));
      } else {
        orig = parseFloat(origAttr) || 0;
      }
      var want = orig + eff;
      var cur = parseFloat(body.style.paddingBottom) || 0;
      if (Math.abs(cur - want) > 0.5) body.style.paddingBottom = want + 'px';
    } catch (e) {}
  }
  // Bar yang posisi terangkatnya tertutup panel/lembar opak (mis.
  // panel playlist YouTube menutupi tempat pil kaca bar) jangan
  // diangkat: lift + clear background hanya meninggalkan tapak
  // transparan yang kelihatan bolong, sementara pilnya sendiri
  // tersembunyi di balik panel. Bar dikembalikan utuh (latar opak +
  // posisi asal) selama tertutup; begitu panel tertutup, bar
  // diangkat lagi seperti biasa. Hanya untuk bar biasa, bukan
  // dialog/sheet (mereka tidak pernah di-clear).
  function pointCovered(x, y, el, z) {
    var hit = null;
    try { hit = document.elementFromPoint(x, y); } catch (e) {}
    if (!hit) return false;
    var vw = window.innerWidth;
    var node = hit;
    for (var d = 0; d < 6 && node; d++) {
      if (node === el || (el.contains && el.contains(node))) return false;
      var cs = null;
      try { cs = window.getComputedStyle(node); } catch (e2) {}
      if (cs) {
        // v1.2.26: penutup HANYA lapisan overlay (fixed/absolute/sticky).
        // Konten halaman biasa (static/relative) yang kebetulan menempati
        // titik terangkat BUKAN penutup: bar justru harus mengambang di
        // atasnya. Tanpa gate ini, halaman yang wadah kontennya berlatar
        // opak (mis. MyTelkomsel Basic) selalu mem-veto lift lewat cabang
        // opaque di bawah — navbar + footer tidak pernah terangkat, kecuali
        // di posisi scroll tertentu yang probe-nya lolos. Panel/sheet/
        // dialog sungguhan semuanya fixed, jadi perilaku v1.2.13 untuk
        // panel playlist YouTube tetap utuh.
        var cpos = cs.position;
        if (cpos !== 'fixed' && cpos !== 'absolute' && cpos !== 'sticky') { node = node.parentElement; continue; }
        var w = node.getBoundingClientRect().width / z;
        if (w >= vw * 0.4 && bgAlpha(cs) >= 0.85) return true;
        var cn = (typeof node.className === 'string') ? node.className : '';
        if (w >= vw * 0.4 && (cn.indexOf('panel') >= 0 || cn.indexOf('sheet') >= 0 || cn.indexOf('entrypoint') >= 0 || cn.indexOf('entry-point') >= 0)) {
          var bi = '';
          try { bi = cs.backgroundImage || ''; } catch (e3) {}
          if (bgAlpha(cs) > 0 || (bi !== '' && bi !== 'none')) return true;
        }
      }
      node = node.parentElement;
    }
    return false;
  }
  function liftSpotCovered(el, px, z) {
    // Ukur tempat pendaratan PINNED: netralkan geseran `translate`
    // halaman sementara (tanpa paint, dalam satu task JS) supaya
    // yang diuji adalah posisi pin lift(), bukan posisi kegeser.
    var savedTr = el.style.getPropertyValue('translate');
    el.style.setProperty('translate', 'none');
    vcbMemo.delete(el);
    var raw = el.getBoundingClientRect();
    var r0 = { top: raw.top / z, bottom: raw.bottom / z, left: raw.left / z, right: raw.right / z, height: raw.height / z, width: raw.width / z };
    if (!isFinite(r0.bottom) || r0.height <= 0 || r0.width <= 0) { el.style.setProperty('translate', savedTr); return false; }
    // v1.2.63: proyeksi pendaratan dari RECT, bukan dari cb alami —
    // posisi natural hanyut scrollY/9 (GEO 15:29 WIT), jadi eff
    // dari cb memproyeksikan pendaratan yang salah. Bar mendarat
    // di target (pin umpan-balik), jadi geser rect sebesar selisih
    // bawah rect ke target; eff boleh negatif (tarik-turun) dan
    // zona target tetap diuji tutupan.
    var target;
    if (typeof window.__mjrPillTop === 'number' && window.__mjrPillTop > 0) target = (window.__mjrPillTop / z) - 24;
    else target = window.innerHeight - px - 38;
    var eff = r0.bottom - target;
    el.style.setProperty('translate', savedTr);
    var top = r0.top - eff;
    var bottom = r0.bottom - eff;
    if (bottom <= 0 || top >= window.innerHeight) return false;
    var midY = Math.max(0, Math.min(window.innerHeight - 1, (top + bottom) / 2));
    var xs = [r0.left + r0.width * 0.5, r0.left + r0.width * 0.25, r0.left + r0.width * 0.75];
    var covered = 0;
    for (var i = 0; i < xs.length; i++) {
      var x = Math.max(0, Math.min(window.innerWidth - 1, xs[i]));
      if (pointCovered(x, midY, el, z)) covered++;
    }
    return covered >= 2;
  }
  var lastDriftedScanAt = 0;
  // v1.2.64: pemindaian bar HANYUT (drifted). Discovery hit-test
  // hanya menjangkau 90px bawah viewport dan gerbang gantung
  // isBottomBar mentok 200px, sementara posisi natural bar fixed
  // bottom:0 hanyut scrollY/9 (GEO 15:29 WIT) — bar yang belum
  // ditemukan atau sempat terlepas di scroll dalam menggantung
  // ribuan px di bawah viewport dan tidak pernah ditemukan lagi
  // (GEO 16:14 WIT: bar tanpa atribut MJR sama sekali di wY=19486,
  // padahal kasus pil kecil terbukti terpegang). Pemindaian ini
  // hanya jalan bila tidak ada bar yang sedang duduk di target.
  // v1.2.65: selektor v1.2.64 BUTA terhadap host YouTube —
  // 'ytm-pivot-bar' tidak cocok dengan 'ytm-pivot-bar-renderer',
  // dan querySelectorAll('div') tidak mencakup custom element.
  // Fase 1 memakai tag/kelas/role semantik yang benar; fase 2
  // menyapu '*' dan hanya jalan bila sebuah bar pernah dipegang
  // (hadBar, mode pemulihan). Pemindaian dibatasi sekali per 2
  // detik saat tidak ada bar di target, supaya halaman tanpa bar
  // tidak membayar sapuan tiap pass.
  function findDriftedBars(px, z) {
    var vh = window.innerHeight;
    var target;
    if (typeof window.__mjrPillTop === 'number' && window.__mjrPillTop > 0) target = (window.__mjrPillTop / z) - 24;
    else target = vh - px - 38;
    for (var i = 0; i < lifted.length; i++) {
      var held = lifted[i];
      if (!held || held.hasAttribute(LIFT_KIND_DIALOG) || held.hasAttribute(LIFT_KIND_SHEET) || held.hasAttribute(COVERED)) continue;
      var hr = cssRect(held, z);
      if (Math.abs(hr.bottom - target) <= 120) return;
    }
    var now = Date.now();
    if (now - lastDriftedScanAt < 2000) return;
    lastDriftedScanAt = now;
    function tryDrifted(el) {
      if (!el || lifted.indexOf(el) !== -1) return false;
      if (el.offsetParent !== null) return false;
      var r = cssRect(el, z);
      if (r.height < 16 || r.height > vh * 0.45 || r.width < 40) return false;
      if (r.top < vh * 0.5 || r.bottom <= vh) return false;
      if (!isSlidBar(el, px, z)) return false;
      var dialog = isOccludedDialog(el, px, z);
      var sheet = !dialog && isBottomSheet(el, px, z);
      if (!sheet && !dialog && liftSpotCovered(el, px, z)) { log('covered skip drifted ' + describe(el)); return false; }
      lifted.push(el);
      if (dialog) el.setAttribute(LIFT_KIND_DIALOG, '1');
      if (sheet) el.setAttribute(LIFT_KIND_SHEET, '1');
      var eff = (sheet || dialog) ? liftSheet(el, px, z) : lift(el, px, z);
      log('liftDrifted ' + describe(el) + ' px=' + px + ' eff=' + eff + ' z=' + z.toFixed(3));
      return true;
    }
    var cands = document.querySelectorAll('nav, header, footer, [role="tablist"], [role="navigation"], div, ytm-pivot-bar-renderer, ytm-pivot-bar, ytm-bottom-nav-bar, ytm-footer-bar, [class*="pivot-bar"], [class*="tabbar"], [class*="tab-bar"], [id*="tabbar"]');
    for (var j = 0; j < cands.length; j++) {
      if (tryDrifted(cands[j])) return;
    }
    if (!hadBar) return;
    var all = document.querySelectorAll('*');
    for (var k = 0; k < all.length; k++) {
      if (tryDrifted(all[k])) return;
    }
  }
  function apply() {
    vcbMemo.clear();
    var px = window.__mjrChromeBottom || 0;
    var z = zoom();
    var vh = window.innerHeight;
    applyBodyPad(z);
    // Keep connected, visible bars lifted without re-validating their
    // rects: re-validation disagrees with the lifted position under
    // zoom and flickers. Hidden/removed bars are restored.
    var kept = [];
    for (var i = 0; i < lifted.length; i++) {
      var prev = lifted[i];
      var pcs = window.getComputedStyle(prev);
      if (prev.isConnected && pcs.display !== 'none' && pcs.visibility !== 'hidden') {
        // Re-validate against the NATURAL position before re-lifting:
        // the pin is stripped for classification, then restored
        // byte-identically (see below). Content that only sat at the
        // viewport bottom while scrolling (a "See all" button, a
        // trailer section) must be released once its natural rect
        // leaves the bottom zone — otherwise it stays glued over
        // the page as a floating glass pill while the user scrolls
        // on (Vidio report 1 Dec 2026: the "Lihat Selengkapnya"
        // button and the Trailer & Extra card floated over the
        // episode grid). The strip-classify-restore dance runs
        // inside one JS task, so no paint happens between the
        // strip and the restore: genuine bars never flicker.
        // v1.2.63: klasifikasi dari posisi NATURAL tanpa
        // menghancurkan pin — pin dilepas sesaat, diklasifikasi,
        // lalu dikembalikan byte-identik dalam satu task JS
        // (tanpa paint), baru lift() umpan-balik mengoreksi dari
        // rect terpin. Reset permanen sebelum lift() akan
        // menghapus pin lama dan membuat rumus umpan-balik
        // menghitung dari natural yang hanyut (kesalahan v1.2.62).
        var hadStyle = prev.hasAttribute('style');
        var savedStyle = prev.getAttribute('style') || '';
        prev.style.bottom = prev.getAttribute(ORIG_BOTTOM) || '';
        prev.style.transform = prev.getAttribute(ORIG_TRANSFORM) || '';
        if (prev.hasAttribute(ORIG_TOP)) prev.style.top = prev.getAttribute(ORIG_TOP) || '';
        if (prev.hasAttribute(ORIG_TRANSLATE)) prev.style.setProperty('translate', prev.getAttribute(ORIG_TRANSLATE) || '');
        if (prev.hasAttribute(ORIG_TRANSITION)) prev.style.setProperty('transition', prev.getAttribute(ORIG_TRANSITION) || '');
        void prev.offsetHeight;
        var sheet = isBottomSheet(prev, px, z);
        var dlg = !sheet && prev.hasAttribute(LIFT_KIND_DIALOG) && isOccludedDialog(prev, px, z);
        var isBar = false;
        var barOnly = false;
        var isSlid = false;
        var covered = false;
        if (!sheet && !dlg) {
          isBar = isBottomBar(prev, px, 70, z) || isOccludedDialog(prev, px, z);
          barOnly = isBottomBar(prev, px, 70, z) && !isOccludedDialog(prev, px, z);
          if (isBar) covered = liftSpotCovered(prev, px, z);
          else { isSlid = isSlidBar(prev, px, z); if (isSlid) covered = liftSpotCovered(prev, px, z); }
        }
        if (hadStyle) prev.setAttribute('style', savedStyle);
        else prev.removeAttribute('style');
        void prev.offsetHeight;
        if (sheet || dlg) { liftSheet(prev, px, z); if (sheet) prev.setAttribute(LIFT_KIND_SHEET, '1'); prev.removeAttribute(RELEASE_VOTES); kept.push(prev); }
        else if (isBar) {
          if (barOnly && covered) { restore(prev); prev.setAttribute(COVERED, '1'); prev.removeAttribute(RELEASE_VOTES); kept.push(prev); }
          else { prev.removeAttribute(COVERED); lift(prev, px, z); prev.removeAttribute(LIFT_KIND_SHEET); prev.removeAttribute(RELEASE_VOTES); kept.push(prev); }
        }
        else if (isSlid) {
          if (covered) { restore(prev); prev.setAttribute(COVERED, '1'); prev.removeAttribute(RELEASE_VOTES); kept.push(prev); }
          else { prev.removeAttribute(COVERED); lift(prev, px, z); prev.removeAttribute(LIFT_KIND_SHEET); prev.removeAttribute(RELEASE_VOTES); kept.push(prev); }
        }
        else if (voteToRelease(prev)) { rememberLostBar(prev); restore(prev); log('release ' + describe(prev)); }
        else { kept.push(prev); }
      }
      else if (!prev.isConnected && voteToRelease(prev)) { rememberLostBar(prev); restore(prev); log('restore ' + describe(prev)); }
      else if (!prev.isConnected) { kept.push(prev); }
      // v1.2.65: bar yang masih terhubung tapi sedang disembunyikan
      // (display:none/visibility:hidden saat slide-away hide-on-scroll
      // YouTube) DITAHAN pinnya tanpa vote: persembunyian itu
      // sementara, dan pin yang dilepas di scroll dalam tidak pernah
      // ditemukan lagi (posisi natural hanyut ribuan px). Node yang
      // benar-benar dilepas halaman (isConnected false) tetap rilis
      // lewat vote seperti biasa, jadi perilaku lepas Vidio utuh.
      else { prev.removeAttribute(RELEASE_VOTES); kept.push(prev); }
    }
    lifted = kept;
    scanLostBars(px, z);
    // v1.1.5: drawer yang sudah diberi padding dipertahankan selama
    // panelnya masih terbuka; padding ditegaskan ulang tiap pass
    // (React bisa me-render ulang area scroll dan menghapus inline
    // style). Occlusion tidak dicek ulang di sini: posisi konten
    // berubah saat drawer di-scroll, dan itu bukan alasan melepas
    // padding.
    var keptDrawers = [];
    for (var d = 0; d < paddedDrawers.length; d++) {
      var pd = paddedDrawers[d];
      var dcs = window.getComputedStyle(pd);
      if (pd.isConnected && dcs.display !== 'none' && dcs.visibility !== 'hidden' && (isDrawerPanelGeometry(pd, z) || isDockedSheet(pd, z))) {
        padDrawer(pd, px, z); stretchDockedSheet(pd, z); fixDrawerTop(pd, z); pd.removeAttribute(RELEASE_VOTES); keptDrawers.push(pd);
      }
      else if (voteToRelease(pd)) { restoreDrawerPad(pd); log('unpad drawer ' + describe(pd)); }
      else { keptDrawers.push(pd); }
    }
    paddedDrawers = keptDrawers;
    // v1.2.15: panel konten inner-scroll (playlist YouTube) — lihat
    // extendPanelScroller di atas. Dipertahankan + ditegaskan ulang
    // tiap pass seperti drawer; dilepas setelah 2 pass tidak cocok.
    // Panel tidak menggerakkan clearance tombol (seperti sheet).
    var keptPanels = [];
    for (var pi = 0; pi < extendedPanels.length; pi++) {
      var prevPanel = extendedPanels[pi];
      var ppcs = window.getComputedStyle(prevPanel);
      if (prevPanel.isConnected && ppcs.display !== 'none' && ppcs.visibility !== 'hidden' && panelIsFullscreen(prevPanel, z)) {
        restorePanelScroller(prevPanel); log('unextend fullscreen panel ' + describe(prevPanel));
      }
      else if (prevPanel.isConnected && ppcs.display !== 'none' && ppcs.visibility !== 'hidden' && stillPanelScroller(prevPanel, px, z)) {
        extendPanelScroller(prevPanel, px, z); prevPanel.removeAttribute(RELEASE_VOTES); keptPanels.push(prevPanel);
      }
      else if (voteToRelease(prevPanel)) { restorePanelScroller(prevPanel); log('unextend panel ' + describe(prevPanel)); }
      else { keptPanels.push(prevPanel); }
    }
    var panelCandidates = findPanelScrollers(px, z);
    for (var qi = 0; qi < panelCandidates.length; qi++) {
      var cand = panelCandidates[qi];
      if (keptPanels.indexOf(cand) === -1 && extendedPanels.indexOf(cand) === -1) {
        extendedPanels.push(cand); keptPanels.push(cand);
        extendPanelScroller(cand, px, z);
        log('extendPanel ' + describe(cand) + ' px=' + px + ' z=' + z.toFixed(3));
      }
    }
    extendedPanels = keptPanels;
    var w = window.innerWidth;
    var xs = [w * 0.1, w * 0.5, w * 0.9];
    var ys = [vh - 2, vh - 30, vh - 60, vh - 90];
    for (var a = 0; a < ys.length; a++) {
      for (var k = 0; k < xs.length; k++) {
        var hit = document.elementFromPoint(xs[k], ys[a]);
        if (!hit) continue;
        hit = deepestAtPoint(hit, xs[k], ys[a]);
        var bar = barFromHit(hit, px, z);
        if (bar && lifted.indexOf(bar) === -1) { var dialog = isOccludedDialog(bar, px, z); var sheet = !dialog && isBottomSheet(bar, px, z); if (!sheet && !dialog && liftSpotCovered(bar, px, z)) { log('covered skip ' + describe(bar)); } else { lifted.push(bar); if (dialog) bar.setAttribute(LIFT_KIND_DIALOG, '1'); if (sheet) bar.setAttribute(LIFT_KIND_SHEET, '1'); var eff = (sheet || dialog) ? liftSheet(bar, px, z) : lift(bar, px, z); log((dialog ? 'liftDialog ' : (sheet ? 'liftSheet ' : 'lift ')) + describe(bar) + ' px=' + px + ' eff=' + eff + ' z=' + z.toFixed(3)); } }
        var drawer = drawerFromHit(hit, px, z);
        if (drawer && paddedDrawers.indexOf(drawer) === -1) { paddedDrawers.push(drawer); var padAmt = padDrawer(drawer, px, z); var topShift = fixDrawerTop(drawer, z); log('padDrawer ' + describe(drawer) + ' px=' + px + ' pad=' + padAmt + ' topShift=' + topShift); }
        var sheet = sheetFromHit(hit, px, z);
        if (sheet && paddedDrawers.indexOf(sheet) === -1) { var padAmt2 = padDrawer(sheet, px, z); if (padAmt2 > 0) { stretchDockedSheet(sheet, z); fixDrawerTop(sheet, z); paddedDrawers.push(sheet); log('padSheet ' + describe(sheet) + ' px=' + px + ' pad=' + padAmt2); } }
      }
    }
    findDriftedBars(px, z);
    if (lifted.length === 0 && hadBar) log('no bar at bottom');
    hadBar = lifted.length > 0;
    // Report the buttons clearance to native, computed here in the
    // page's own coordinate system: the pill top is planted by
    // native (window.__mjrPillTop, web-view points, zoom-corrected
    // below) — deriving it from the overlap read ~34pt low (the
    // bottom safe-area inset) and floated the buttons too high.
    // The buttons sit 16pt above the highest lifted bar top.
    // Sheets and dialogs do not drive the buttons: a tall sheet's
    // top would park them near the top of the screen. Hysteresis
    // (>4px) keeps the buttons still while scrolling. The widest
    // clearance wins (highest bar).
    var clearance = null;
    var pillTop = (typeof window.__mjrPillTop === 'number' && window.__mjrPillTop > 0) ? (window.__mjrPillTop / z) : (vh - px + 20);
    for (var m = 0; m < lifted.length; m++) {
      var topEl = lifted[m];
      if (topEl.hasAttribute(LIFT_KIND_DIALOG) || topEl.hasAttribute(LIFT_KIND_SHEET) || topEl.hasAttribute(COVERED)) continue;
      // Only bars actually sitting at the bottom drive the buttons:
      // a stale or detached node reports a zero rect whose top
      // parks the buttons near the top of the screen, and an absurd
      // clearance is never real (a bar top above mid-screen).
      var tr = cssRect(topEl, z);
      if (tr.height <= 0 || tr.bottom <= 0) continue;
      // Anchor on the bottom-most content row (the nav strip
      // itself), not the element box or the whole content span: a
      // tall bottom container parked the buttons mid-screen on
      // v1.0.59. The buttons hug the strip, 8pt above its top
      // edge, and no clearance may exceed 104pt — a stale or
      // mismeasured value can never park them mid-screen again.
      var anchorTop = anchorTopForButtons(topEl, z, tr);
      var c = pillTop - anchorTop + 8;
      if (c > 104) c = 104;
      if (clearance === null || c > clearance) clearance = c;
    }
    if (clearance === null) {
      // Report "no bar" explicitly, including on pages that never
      // had one (GitHub): otherwise native never hears anything and
      // the buttons stay at the 100pt pre-report default forever.
      if (lastPostedClearance !== null || !noBarPosted) { lastPostedClearance = null; noBarPosted = true; postLiftGeometry(null); }
    } else if (lastPostedClearance === null || Math.abs(clearance - lastPostedClearance) > 4) {
      noBarPosted = false;
      lastPostedClearance = clearance;
      postLiftGeometry(clearance);
    }
    // Flush our own mutations synchronously: the observer above
    // watches style/class attributes, so apply()'s own writes would
    // otherwise re-trigger schedule() every 350ms forever. Genuine
    // page mutations that land after this flush still schedule
    // normally, and the 1s tick bounds staleness.
    if (mo && typeof mo.takeRecords === 'function') { mo.takeRecords(); }
    vcbMemo.clear();
  }
  // Fast visual-viewport sync: while the visual viewport moves
  // (iOS rubber-band / keyboard), re-apply the lift transform from
  // the stored values without waiting for the 350ms schedule()
  // throttle or re-measuring. Sheets and dialogs are excluded:
  // only bottom bars get the compensation.
  function syncLiftedVisualViewport() {
    if (!lifted || !lifted.length || !window.visualViewport) return;
    var z = zoom();
    for (var i = 0; i < lifted.length; i++) {
      var el = lifted[i];
      if (!el || !el.isConnected) continue;
      if (el.hasAttribute(LIFT_KIND_DIALOG) || el.hasAttribute(LIFT_KIND_SHEET) || el.hasAttribute(COVERED)) continue;
      var eff = parseFloat(el.getAttribute(LIFT_PX) || '0');
      var origTransform = el.getAttribute(ORIG_TRANSFORM) || '';
      var origBottom = el.getAttribute(ORIG_BOTTOM) || '';
      var moved = el.getAttribute('data-mjr-moved') === '1';
      // v1.2.61: tegaskan kembali pin !important (bukan tulisan
      // biasa yang akan MENURUNKAN prioritas pin). Bar eff==0 tetap
      // dikunci slide-nya; bar tertutup (covered) dilewati.
      el.style.setProperty('translate', 'none', 'important');
      if (eff !== 0) {
        // v1.2.62: buildLiftedTransform untuk KEDUA cabang — cabang
        // moved=1 di v1.2.61 menulis origTransform polos dan
        // menghilangkan kompensasi visual-viewport (vvShift),
        // sehingga bar melompat naik sebesar vvTop saat vv-scroll.
        applyPinTransformIfChanged(el, buildLiftedTransform(origTransform, eff, moved, z));
        var curB = parseFloat(el.style.getPropertyValue('bottom') || 'NaN');
        if (curB !== eff || el.style.getPropertyPriority('bottom') !== 'important') el.style.setProperty('bottom', eff + 'px', 'important');
      } else {
        applyTransformIfChanged(el, origTransform);
        if (el.style.bottom !== origBottom) el.style.bottom = origBottom;
      }
    }
  }
  function scheduleVisualViewportSync() {
    if (!window.visualViewport || vvRafId !== null) return;
    vvRafId = requestAnimationFrame(function () {
      vvRafId = null;
      syncLiftedVisualViewport();
    });
  }
  function schedule() {
    if (scheduled) return;
    scheduled = true;
    var delay = Math.max(0, 350 - (Date.now() - lastApply));
    setTimeout(function () { scheduled = false; lastApply = Date.now(); apply(); }, delay);
  }
  window.__mjrSetChromeBottom = function (px) {
    window.__mjrChromeBottom = px;
    // A push means real geometry changed: drop the scroll hold so
    // the next pass re-asserts from the fresh value immediately
    // instead of freezing a stale lift mid-scroll.
    lastScrollAt = 0;
    schedule();
  };
  function watch() {
    schedule();
    if (window.MutationObserver) {
      mo = new MutationObserver(schedule);
      mo.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['style', 'class'] });
    }
    window.addEventListener('resize', schedule);
    window.addEventListener('orientationchange', schedule);
    window.addEventListener('scroll', schedule);
    window.addEventListener('scroll', scheduleScrollRelock, { passive: true });
    window.addEventListener('scroll', function () { lastScrollAt = Date.now(); }, true);
    // The visual viewport shifts when scrolling settles at the ends
    // and when the keyboard opens/closes; re-lock after those too.
    // The rAF sync keeps lifted bars visually still while the
    // visual viewport moves (iOS rubber-band) without waiting for
    // the 350ms schedule() throttle.
    if (window.visualViewport) {
      window.visualViewport.addEventListener('scroll', function () {
        lastScrollAt = Date.now();
        syncLiftedVisualViewport();
        scheduleVisualViewportSync();
        schedule();
      }, { passive: true });
      window.visualViewport.addEventListener('resize', function () {
        syncLiftedVisualViewport();
        scheduleVisualViewportSync();
        schedule();
      }, { passive: true });
    }
    // Re-apply on a 1s tick as well: on mostly-static pages the
    // MutationObserver goes quiet and a load-time transient (a tall
    // skeleton/overlay briefly qualifying as a bar) would freeze a
    // stale lift and a stale button clearance forever. The tick
    // re-validates and re-posts; the 2-vote release rule keeps it
    // from flickering genuine bars.
    setInterval(function () { schedule(); }, 1000);
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', watch);
  else watch();
})();
"""

    /// Enters Picture in Picture on the playing (or first) <video>.
    /// Returns a JSON diagnostic so a failed attempt on-device says WHY:
    /// video count, paused state, whether the webkit PiP function exists,
    /// what webkitSupportsPresentationMode reported, and whether the
    /// video carried a disablepictureinpicture attribute (removed first).
    static let pipScript = """
    (function(){
      var out = {status: 'unknown', videos: 0, paused: true, hasFn: false, supports: null, disabled: false, area: 0};
      var vids = Array.prototype.slice.call(document.querySelectorAll('video'));
      out.videos = vids.length;
      if (!vids.length) { out.status = 'none'; return JSON.stringify(out); }
      // Pick the video the user is actually watching: the largest visible
      // one, preferring one that is playing. YouTube pages can carry
      // extra hidden/preview <video> elements; taking the first one
      // often targets a video the user never sees.
      function areaOf(el) {
        try { var r = el.getBoundingClientRect(); return Math.max(0, r.width) * Math.max(0, r.height); } catch (e) { return 0; }
      }
      var best = null, bestArea = -1, bestPlaying = null, bestPlayingArea = -1;
      for (var i = 0; i < vids.length; i++) {
        var a = areaOf(vids[i]);
        if (a > bestArea) { bestArea = a; best = vids[i]; }
        if (!vids[i].paused && a > bestPlayingArea) { bestPlayingArea = a; bestPlaying = vids[i]; }
      }
      var v = bestPlaying || best;
      out.area = Math.round(bestPlaying ? bestPlayingArea : bestArea);
      out.paused = !!v.paused;
      out.hasFn = (typeof v.webkitSetPresentationMode === 'function');
      try { out.disabled = v.hasAttribute('disablepictureinpicture'); v.removeAttribute('disablepictureinpicture'); } catch (e) {}
      try { if (typeof v.webkitSupportsPresentationMode === 'function') out.supports = v.webkitSupportsPresentationMode('picture-in-picture'); } catch (e2) {}
      function attempt() {
        try {
          if (typeof v.webkitSetPresentationMode === 'function') {
            v.webkitSetPresentationMode('picture-in-picture');
            return true;
          }
        } catch (e3) {}
        try { if (v.requestPictureInPicture) { var p = v.requestPictureInPicture(); if (p && p.catch) p.catch(function(){}); return true; } } catch (e4) {}
        return false;
      }
      if (!v.paused) {
        var ok = attempt();
        if (!ok) setTimeout(function(){ attempt(); }, 500);
        out.status = ok ? 'pip' : 'unsupported';
        return JSON.stringify(out);
      }
      try { var pr = v.play(); if (pr && pr.catch) pr.catch(function(){}); } catch (e5) {}
      setTimeout(function(){ attempt(); }, 500);
      out.status = 'pip-playing';
      return JSON.stringify(out);
    })()
    """

    /// Picture in Picture button. WebKit only accepts entering PiP in
    /// response to a real tap on the page, so evaluated JavaScript from
    /// the native menu cannot do it reliably: the button lives in the
    /// page itself. On YouTube it is inserted into the player's own
    /// control bar, right before the fullscreen button; on other pages
    /// it floats anchored to the video's top-right corner, just below
    /// the player's settings (gear) button when one is visible there,
    /// so the gear stays tappable.
    static let pipButtonScript = """
    (function() {
      if (window.__mjrPiPButton) return;
      window.__mjrPiPButton = true;
      var btn = null, btnMode = '';
      function bestVideo() {
        var vids = document.querySelectorAll('video');
        var best = null, bestArea = 0, bestPlaying = null, bestPlayingArea = 0;
        for (var i = 0; i < vids.length; i++) {
          var v = vids[i];
          if (v.readyState < 2 || v.videoWidth < 200) continue;
          var r = v.getBoundingClientRect();
          var a = Math.max(0, r.width) * Math.max(0, r.height);
          if (a <= 0) continue;
          if (a > bestArea) { bestArea = a; best = v; }
          if (!v.paused && !v.ended && a > bestPlayingArea) { bestPlayingArea = a; bestPlaying = v; }
        }
        return bestPlaying || best;
      }
      function inPiP(v) {
        try { return v.webkitPresentationMode === 'picture-in-picture'; } catch (e) { return false; }
      }
      function enterPiP() {
        var target = bestVideo();
        if (!target) return;
        try { target.removeAttribute('disablepictureinpicture'); } catch (e) {}
        function attempt() {
          try {
            if (typeof target.webkitSetPresentationMode === 'function') {
              target.webkitSetPresentationMode('picture-in-picture');
              return true;
            }
          } catch (e2) {}
          try { if (target.requestPictureInPicture) { var p = target.requestPictureInPicture(); if (p && p.catch) p.catch(function(){}); return true; } } catch (e3) {}
          return false;
        }
        if (target.paused || target.ended) {
          try { var pr = target.play(); if (pr && pr.catch) pr.catch(function(){}); } catch (e4) {}
          setTimeout(function(){ attempt(); }, 500);
        } else {
          if (!attempt()) setTimeout(function(){ attempt(); }, 500);
        }
      }
      function ytControls() {
        var fs = document.querySelector('.ytp-fullscreen-button');
        if (fs && fs.parentElement) return { bar: fs.parentElement, fsBtn: fs };
        var rc = document.querySelector('.ytp-right-controls');
        if (rc) return { bar: rc, fsBtn: null };
        return null;
      }
      function createButton() {
        var b = document.createElement('button');
        b.setAttribute('aria-label', 'Picture in Picture');
        b.setAttribute('title', 'Picture in Picture');
        b.addEventListener('click', function(ev) {
          ev.preventDefault(); ev.stopPropagation();
          enterPiP();
        });
        return b;
      }
      function styleForChrome(b) {
        b.className = 'ytp-button';
        b.innerHTML = '<svg width="24" height="24" viewBox="0 0 24 24" fill="#fff"><path d="M19 11h-8v6h8v-6zm4 8V4.98C23 3.88 22.1 3 21 3H3c-1.1 0-2 .88-2 1.98V19c0 1.1.9 2 2 2h18c1.1 0 2-.9 2-2zm-2 .02H3V4.97h18v14.05z"/></svg>';
        b.style.cssText = 'display:flex;align-items:center;justify-content:center;background:transparent;border:0;padding:0;cursor:pointer;';
      }
      function styleForFloat(b) {
        b.className = '';
        b.textContent = 'PiP';
        b.style.cssText = 'position:fixed;z-index:2147483647;padding:8px 14px;border:0;border-radius:999px;background:rgba(0,0,0,0.65);color:#fff;font:600 13px -apple-system,system-ui,sans-serif;box-shadow:0 2px 10px rgba(0,0,0,0.35);';
      }
      function gearRect(v, r) {
        var gear = document.querySelector('.ytp-settings-button');
        if (gear) {
          var g = gear.getBoundingClientRect();
          if (g.width > 0 && g.height > 0 && g.right >= r.left && g.left <= r.right && g.bottom >= r.top && g.top <= r.bottom) {
            var cs = null;
            try { cs = window.getComputedStyle(gear); } catch (e) {}
            if (!cs || (cs.display !== 'none' && cs.visibility !== 'hidden')) return g;
          }
        }
        // Sweep the top-right strip instead of probing one point: the
        // old single point (right-24, top+24) often landed in a gap
        // between the small top controls, found no button, and the
        // pill fell back to the video's top-right corner — right on
        // top of the gear. Probe a grid, keep every button in the top
        // strip, and use the rightmost one: the corner control.
        var wasHidden = false;
        if (btn) { wasHidden = (btn.style.display === 'none'); btn.style.display = 'none'; }
        var candidates = [];
        for (var yy = 0; yy < 3; yy++) {
          var py = r.top + 20 + yy * 16;
          if (py < 0 || py > window.innerHeight) continue;
          for (var dx = 12; dx <= 180; dx += 16) {
            var px = r.right - dx;
            if (px < 0 || px > window.innerWidth) continue;
            var hit = null;
            try { hit = document.elementFromPoint(px, py); } catch (e2) {}
            while (hit && hit.shadowRoot) {
              var inner = null;
              try { inner = hit.shadowRoot.elementFromPoint(px, py); } catch (e3) {}
              if (!inner || inner === hit) break;
              hit = inner;
            }
            for (var d = 0; d < 6 && hit; d++) {
              if (hit === btn) break;
              var tag = hit.tagName;
              if (tag === 'BUTTON' || (hit.getAttribute && hit.getAttribute('role') === 'button')) {
                var q = hit.getBoundingClientRect();
                if (q.width > 0 && q.height > 0 && q.top >= r.top - 4 && q.top <= r.top + 90) candidates.push(q);
                break;
              }
              hit = hit.parentElement;
            }
          }
        }
        if (btn && !wasHidden) btn.style.display = '';
        if (!candidates.length) return null;
        var best = candidates[0];
        for (var i = 1; i < candidates.length; i++) { if (candidates[i].right > best.right) best = candidates[i]; }
        return best;
      }
      function buttonAtPoint(px, py) {
        var hit = null;
        try { hit = document.elementFromPoint(px, py); } catch (e) {}
        while (hit && hit.shadowRoot) {
          var inner = null;
          try { inner = hit.shadowRoot.elementFromPoint(px, py); } catch (e2) {}
          if (!inner || inner === hit) break;
          hit = inner;
        }
        for (var d = 0; d < 6 && hit; d++) {
          var tag = hit.tagName;
          if (tag === 'BUTTON' || (hit.getAttribute && hit.getAttribute('role') === 'button')) return hit;
          hit = hit.parentElement;
        }
        return null;
      }
      function pillBlocker(pr) {
        var pts = [
          [pr.left + 4, pr.top + 4], [pr.right - 4, pr.top + 4],
          [pr.left + pr.width / 2, pr.top + pr.height / 2],
          [pr.left + 4, pr.bottom - 4], [pr.right - 4, pr.bottom - 4]
        ];
        for (var i = 0; i < pts.length; i++) {
          var b = buttonAtPoint(pts[i][0], pts[i][1]);
          if (b) {
            var q = b.getBoundingClientRect();
            if (q.width > 0 && q.height > 0) return q;
          }
        }
        return null;
      }
      function unblockPill(btnEl, r) {
        for (var tries = 0; tries < 4; tries++) {
          var pr = btnEl.getBoundingClientRect();
          if (pr.width <= 0) break;
          btnEl.style.display = 'none';
          var blocker = pillBlocker(pr);
          btnEl.style.display = '';
          if (!blocker) break;
          var below = blocker.bottom + 8;
          if (below + pr.height <= r.bottom + 4) {
            btnEl.style.top = below + 'px';
          } else {
            var left = blocker.left - pr.width - 8;
            if (left >= r.left) { btnEl.style.left = Math.max(8, left) + 'px'; }
            else break;
          }
        }
      }
      function refresh() {
        var v = bestVideo();
        var show = !!(v && !v.ended && !inPiP(v));
        if (!show) { if (btn) btn.style.display = 'none'; return; }
        var yt = ytControls();
        if (yt) {
          if (!btn || !btn.isConnected || btnMode !== 'chrome') {
            btn = createButton();
            styleForChrome(btn);
            btnMode = 'chrome';
          }
          if (btn.parentNode !== yt.bar) {
            if (yt.fsBtn) yt.bar.insertBefore(btn, yt.fsBtn);
            else yt.bar.appendChild(btn);
          }
          btn.style.display = '';
        } else {
          if (document.webkitFullscreenElement) { if (btn) btn.style.display = 'none'; return; }
          if (!btn || !btn.isConnected || btnMode !== 'float') {
            btn = createButton();
            styleForFloat(btn);
            btnMode = 'float';
          }
          if (btn.parentNode !== document.documentElement) document.documentElement.appendChild(btn);
          var r = v.getBoundingClientRect();
          var g = gearRect(v, r);
          if (g) {
            btn.style.left = Math.max(8, g.right - 64) + 'px';
            btn.style.top = (g.bottom + 8) + 'px';
          } else {
            btn.style.left = Math.max(8, r.right - 64) + 'px';
            btn.style.top = Math.max(8, r.top + 10) + 'px';
          }
          // Verifikasi posisi: geser pil sampai tidak ada tombol lain
          // di bawahnya (mini-player Beranda punya tombol sudut yang
          // lolos dari sweep gear). Tetap dua player: tidak ada kontrol
          // yang disembunyikan, hanya posisi pil yang geser.
          btn.style.display = '';
          unblockPill(btn, r);
        }
      }
      document.addEventListener('play', refresh, true);
      document.addEventListener('pause', refresh, true);
      document.addEventListener('webkitpresentationmodechanged', refresh, true);
      window.addEventListener('scroll', refresh, true);
      window.addEventListener('resize', refresh);
      setInterval(refresh, 1000);
      refresh();
    })()
    """

    /// Address detection (heuristic): street addresses ("Jl. …", "Jalan …"
    /// with a number) become links to a Google Maps search, where route
    /// and local info are shown. Runs on an interval so late-loaded
    /// content is caught too; already-linked text is left alone.
    static let addressDetectorScript = """
    (function() {
      if (window.__mjrAddrDetect) return;
      window.__mjrAddrDetect = true;
      var ADDR_RE = /\\b(Jl\\.?|Jalan)\\s+[A-ZÀ-ÿ0-9][^<\\n,;]{3,60}/g;
      function scan() {
        if (!document.body) return;
        var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null);
        var nodes = [], checked = 0;
        while (walker.nextNode() && checked < 400) { nodes.push(walker.currentNode); checked++; }
        for (var i = 0; i < nodes.length; i++) {
          var node = nodes[i];
          var parent = node.parentElement;
          if (!parent) continue;
          var tag = parent.tagName;
          if (tag === 'A' || tag === 'SCRIPT' || tag === 'STYLE' || tag === 'TEXTAREA' || tag === 'INPUT' || tag === 'BUTTON' || tag === 'SELECT') continue;
          if (parent.closest && parent.closest('a, .__mjrAddr')) continue;
          var text = node.nodeValue || '';
          ADDR_RE.lastIndex = 0;
          var m = ADDR_RE.exec(text);
          if (!m || !/\\d/.test(m[0])) continue;
          var match = m[0].replace(/\\s+$/, '');
          var rest = node.splitText(m.index);
          rest.splitText(match.length);
          var link = document.createElement('a');
          link.textContent = match;
          link.href = 'https://www.google.com/maps/search/?api=1&query=' + encodeURIComponent(match);
          link.className = '__mjrAddr';
          link.style.cssText = 'text-decoration:underline dotted;';
          rest.parentNode.replaceChild(link, rest);
        }
      }
      setTimeout(scan, 800);
      setInterval(scan, 3000);
    })()
    """

    /// Freeze timers, per site (opt-in, document start, before page
    /// scripts run): on a listed host, setTimeout/setInterval are
    /// replaced with no-ops, so countdown and trial timers never tick
    /// and the page's timer-driven state stays frozen. Unlike the
    /// timer bypass (which speeds timers up), this stops them. It only
    /// affects timers in page JavaScript — waits enforced server-side
    /// or by human-verification gates are untouched, and pages whose
    /// own rendering depends on timers may look stuck; that is the
    /// point of freezing, so it is per-site only.
    /// Normalises a user-typed host entry ("https://www.contoh.com/x",
    /// "WWW.Contoh.COM:8080") to a bare lowercase host ("contoh.com"),
    /// so freeze/exception lists match regardless of how the host was
    /// entered or whether the page is on www. or a subdomain.
    static func cleanHostEntry(_ raw: String) -> String {
        var h = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let range = h.range(of: "://") { h = String(h[range.upperBound...]) }
        if let slash = h.firstIndex(of: "/") { h = String(h[..<slash]) }
        if let q = h.firstIndex(of: "?") { h = String(h[..<q]) }
        if let colon = h.firstIndex(of: ":") { h = String(h[..<colon]) }
        while h.hasSuffix(".") { h.removeLast() }
        return h
    }

    static func timerFreezeScript(hosts: [String]) -> String {
        // Only hostname-safe characters reach the script, so a crafted
        // host entry cannot break out of the embedded JS string.
        let list = hosts.map { BrowserSession.cleanHostEntry($0) }
            .filter { !$0.isEmpty }
            .map { host in
                "\"" + host.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" } + "\""
            }.joined(separator: ",")
        return """
        (function() {
          if (window.__mjrTimerFrozen) return;
          var HOSTS = [\(list)];
          var host = (location.hostname || '').toLowerCase();
          var bare = host.replace(/^www\\./, '');
          function norm(h) { return h.replace(/^www\\./, ''); }
          var match = HOSTS.some(function(h) {
            h = norm(h);
            return bare === h || bare.endsWith('.' + h);
          });
          if (!match) return;
          window.__mjrTimerFrozen = true;
          window.setTimeout = function() { return 0; };
          window.setInterval = function() { return 0; };
        })()
        """
    }

    /// No-redirect mode: clicks on download links go straight to the
    /// link's own URL instead of through the page's click handlers
    /// (which open ad popups and never follow the link), and cross-host
    /// window.open calls are dropped. An overlay scan unblocks download
    /// buttons covered by invisible overlay elements (the sfile.co trace
    /// showed the button covered by an overlay whose click opened a
    /// Shopee affiliate popup while the real download never started).
    /// Same-host popups and ordinary tapped links are untouched.
    /// Trigger hrefs (javascript:, data:, ...) are never intercepted:
    /// the page's own click handler is the behaviour there.
    static let redirectBlockScript = """
    (function() {
      if (window.__mjrNoRedirect) return;
      window.__mjrNoRedirect = true;
      var FILE_EXT = /\\.(zip|rar|7z|apk|ipa|dmg|exe|msi|pkg|iso|torrent|mp4|mkv|mov|mp3|flac|epub)(\\?|#|$)/i;
      function resolve(href) {
        try { return new URL(href, location.href); } catch (e) { return null; }
      }
      function isFileURL(u) { return FILE_EXT.test(u.pathname); }
      function isCrossHost(u) { return u.hostname !== location.hostname; }
      var nativeOpen = window.open.bind(window);
      window.open = function(url, target, features) {
        if (url == null || url === '') return null;
        var u = resolve(String(url));
        if (!u) return null;
        if (isCrossHost(u)) {
          if (isFileURL(u)) { location.assign(u.href); }
          return null;
        }
        return nativeOpen.apply(window, arguments);
      };
      document.addEventListener('click', function(ev) {
        var t = ev.target;
        var a = t && t.closest ? t.closest('a[href]') : null;
        if (!a) return;
        var href = a.getAttribute('href');
        if (!href || href.charAt(0) === '#') return;
        var u = resolve(href);
        if (!u) return;
        // Trigger hrefs are not destinations: a javascript: (or
        // data:/mailto:/tel:) anchor is a BUTTON whose page handler
        // IS the behaviour -- countdown download buttons use
        // href="javascript:void(0)" and start their timer in the
        // click handler. Taking over here (preventDefault +
        // stopImmediatePropagation) kills that handler, and
        // location.assign() of a javascript: URL goes nowhere, so
        // the tap looks completely dead. Only http(s) hrefs are
        // ever taken over, on every site.
        if (u.protocol !== 'http:' && u.protocol !== 'https:') return;
        var text = a.innerText || '';
        var isDownload = isFileURL(u) || /\\/download\\//i.test(u.pathname) ||
          a.hasAttribute('download') || /download|unduh/i.test(text);
        if (isDownload) {
          ev.preventDefault();
          ev.stopPropagation();
          ev.stopImmediatePropagation();
          location.assign(u.href);
          return;
        }
        if (a.target === '_blank' && isCrossHost(u)) {
          ev.preventDefault();
          ev.stopPropagation();
          ev.stopImmediatePropagation();
          location.assign(u.href);
        }
      }, true);
      function unblockOverlays() {
        try {
          if (!document.body) return;
          var els = document.querySelectorAll('a[href], button');
          for (var i = 0; i < els.length; i++) {
            var el = els[i];
            var text = el.innerText || '';
            if (!/download|unduh/i.test(text)) continue;
            var r = el.getBoundingClientRect();
            if (r.width === 0 || r.height === 0) continue;
            var top = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
            if (!top || top === el || el.contains(top)) continue;
            var node = top, isAncestor = false;
            while (node) { if (node === el) { isAncestor = true; break; } node = node.parentElement; }
            if (isAncestor) continue;
            // Never kill a dialog/modal layer: GitHub's Primer
            // dialog (a native <dialog> whose class carries
            // "Overlay") was pointer-events-none'd here the moment
            // it covered a download button, leaving the whole
            // dialog visible but untappable (taps fell through to
            // <html>). Modals are UI, never ad overlays.
            if (top.closest && top.closest('dialog, [role="dialog"], [role="alertdialog"], [aria-modal="true"]')) continue;
            var cls = (top.id || '') + ' ' + (top.className || '');
            // Only kill the covering element when it actually looks
            // like an ad overlay. The old textless-element branch
            // permanently disabled taps on ANY transparent layer
            // covering a button (loading veils, thumbnail frames,
            // sticky layers) — taps that randomly stopped working
            // depending on scroll position. Bare "overlay" is not
            // ad evidence on its own (legit UI layers use it) and
            // stays out of the pattern.
            if (/ad|ads|promo|banner|popup|affiliate/i.test(cls)) {
              top.style.pointerEvents = 'none';
            }
          }
        } catch (e) {}
      }
      setInterval(unblockOverlays, 600);
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', unblockOverlays);
      } else {
        unblockOverlays();
      }
    })()
    """

    /// Removes AdSense / interstitial ad leftovers that content rules
    /// alone cannot collapse. Network blocks stop the ad payload, but
    /// the page's own slot markup stays behind: on SnapSave the empty
    /// grey box plus its "ADVERTISEMENT" label, and the full-screen
    /// AdSense vignette overlay (AdChoices "(i)" + "Tutup") that the
    /// Auto Ads script injects on navigation. This script runs only
    /// while AdBlock is on, watches for late-injected nodes, and:
    ///  - stubs adsbygoogle.push so a script that does load cannot
    ///    render a unit or a vignette;
    ///  - removes ad iframes / adsbygoogle slots, then hides a parent
    ///    that is left containing only the ADVERTISEMENT label;
    ///  - removes a full-screen fixed overlay only when it carries
    ///    ad evidence (ad iframe/slot, AdChoices link, a
    ///    vignette/google_ads id/class, or the SnapSave fake-continue
    ///    text pair "Melanjutkan / Unduhan sudah siap", which the
    ///    user confirmed is itself an ad) — the site's real download
    ///    form and results have none of those and are never touched;
    ///  - removes the in-flow fake-continue block too (smallest
    ///    container holding only that text pair, with no form, video
    ///    or real download link inside);
    ///  - restores page scrolling if removing the overlay left the
    ///    body locked. No element is removed on text or size alone.
    /// Web cleanup on EVERY site, plus Terabox inline play.
    /// Layer 1 (all hosts): hides ads, recommendations, app-install
    /// nags and promo popups anywhere - Google ad slots, sponsored
    /// boxes, Taboola/Outbrain widgets, ad iframes, "Open in App" /
    /// "Get the App" banners, "Recommended for you" / "You may also
    /// like" sections and app/Premium/upgrade modals. Layer 2
    /// (Terabox hosts only): on Terabox share pages the script also
    /// makes the video play directly in the web view instead of
    /// pushing the user to the Terabox app. Layer 3 (every other
    /// host): automatic stream detection - when a page shows a dead
    /// video preview (a box with a duration overlay and a poster,
    /// an app nag or a play label, but no working video) and the
    /// page itself already exposes a playable stream URL (a video
    /// tag, an og:video / twitter:player:stream meta, or a .m3u8 /
    /// .mp4 URL inside an inline script), the script injects a
    /// native video player over the preview with the first working
    /// URL, trying the next one if it errors. Ad hosts are skipped.
    /// It cannot conjure access: login walls, DRM and paid
    /// subscriptions (Vidio, Maxstream) still need an account or a
    /// subscription, because their streams refuse to play without
    /// one - no script can invent that permission.
    ///  - hides the app nags ("Putar di dalam App" / "Unduh TeraBox"
    ///    / "Buka App" / "Lihat di TeraBox" and the "Nikmati kontrol
    ///    kecepatan..." promo bar) with display:none instead of
    ///    removing them, so the page cannot fight back by re-adding
    ///    a removed node;
    ///  - builds the stream itself, the way Terabox's own WAP player
    ///    does: same host + /share/streaming.m3u8, type M3U8_AUTO_480
    ///    on Safari (WKWebView), sign = HMAC-SHA1(clienttype + channel
    ///    + browserid + timestamp) with Terabox's public key, browserid
    ///    read from document.cookie (it is not HttpOnly) and jsToken
    ///    from window.jsToken. The share (shareid/uk/file list) comes
    ///    from a same-origin /api/shorturlinfo fetch;
    ///  - probes qualities 480 -> 360 -> 720 -> 1080 (clienttype 0,
    ///    then 5) by fetching each .m3u8 and taking the first whose
    ///    body starts with #EXTM3U, then injects a native <video
    ///    controls playsinline> over the grey preview box (found by
    ///    its HH:MM:SS | size overlay). If the video later errors,
    ///    it advances to the next quality.
    /// v1.0.91 cleanup: the same sweep also hides the page's ads,
    ///    recommendations and app/promo popups so the web view is clean:
    ///    WAP ad classes (.ad-container/.ad-box/.ad-mask/.ad-more/
    ///    .ad-crumbs/.ad-eggplant/.ad-direct/.ad-btn/.adS and the
    ///    ading-*/ader-* families), anything with "recommend" in its
    ///    class, the upload tooltip (.top-tooltip-upload-mask), the
    ///    promo cards found by their exact text ("Bagikan dan dapatkan
    ///    banyak uang", "Premium Exclusive 50% OFF", "Premium 50% OFF",
    ///    "Analisis Cerdas AI", "Klien PC", the "Harap simpan terlebih
    ///    dahulu..." toast over the video, the "Pindai kode QR..."
    ///    tooltip, any "Rekomendasi" section) and any modal/popup whose
    ///    text pushes the app, Premium or an upload. The promo hiding
    ///    takes the smallest element holding the phrase and walks up
    ///    to its card, but never past an ancestor holding the video,
    ///    a file link, or the Unduh / Simpan Ke TeraBox / Masuk buttons,
    ///    and never hides a file name. Functional elements stay: the
    ///    file list, names, sizes, durations, the preview/player and
    ///    the Unduh and Simpan Ke TeraBox buttons. Cleanup runs once a
    ///    second with the full sweep, never on the debounced light one.
    /// v1.0.90 hardening (v1.0.89 hung the page on load): the old
    /// script ran three full-DOM innerText scans on EVERY DOM
    /// mutation while the SPA was still mounting, which starves the
    /// page's own load. Now the MutationObserver only schedules a
    /// debounced light sweep (nags only, 400 ms trailing), the
    /// expensive preview search runs at most once a second, all
    /// text checks use textContent (no layout), injection waits
    /// until document.readyState is complete, and a failing
    /// shorturlinfo resolve gives up after 3 tries per link.
    /// Needs crypto.subtle (HTTPS, iOS 16+) and a readable
    /// browserid cookie; without either it leaves the page alone.
    /// Self-gated on the hostname, so it is a no-op everywhere else.
    static let teraboxAppBypassScript = """
    (function() {
      if (window.__mjrTeraboxBypass) return;
      window.__mjrTeraboxBypass = true;
      var host = (location.hostname || '').toLowerCase();
      var isTerabox = host.indexOf('terabox') >= 0 || host.indexOf('mirrobox') >= 0 || host.indexOf('1024tera') >= 0;
      var HMAC_KEY = 'iuuPc64E4Fhn0rTXEzrnbLph0o5qyEEa';
      var QUALITIES = ['M3U8_AUTO_480', 'M3U8_AUTO_360', 'M3U8_AUTO_720', 'M3U8_AUTO_1080'];
      var busy = false;
      var info = null;
      var infoSurl = '';
      var infoFails = 0;
      var current = null;
      var sweepTimer = null;
      function textOf(el) { return el.textContent || ''; }
      function cookieVal(name) {
        var parts = (document.cookie || '').split(';');
        for (var i = 0; i < parts.length; i++) {
          var p = parts[i].trim();
          if (p.indexOf(name + '=') === 0) return p.substring(name.length + 1);
        }
        return '';
      }
      function getSurl() {
        try {
          var q = new URLSearchParams(location.search).get('surl');
          if (q) return q;
        } catch (e) {}
        var links = document.querySelectorAll('a[href*="surl="]');
        for (var i = 0; i < links.length; i++) {
          var h = links[i].getAttribute('href') || '';
          var k = h.indexOf('surl=');
          if (k >= 0) {
            var v = h.substring(k + 5).split('&')[0].split('#')[0];
            if (v) { try { return decodeURIComponent(v); } catch (e2) { return v; } }
          }
        }
        return '';
      }
      function isNumStr(s) {
        if (!s || s.length === 0 || s.length > 2) return false;
        for (var i = 0; i < s.length; i++) { var c = s.charCodeAt(i); if (c < 48 || c > 57) return false; }
        return true;
      }
      function hasDuration(t) {
        var segs = (t || '').split('|');
        for (var i = 0; i < segs.length; i++) {
          var p = segs[i].trim().split(':');
          if (p.length === 3 && isNumStr(p[0]) && isNumStr(p[1]) && isNumStr(p[2])) return true;
        }
        return false;
      }
      function findPreviewBox() {
        var els = document.querySelectorAll('div, section');
        var best = null;
        for (var i = 0; i < els.length; i++) {
          var el = els[i];
          if (el.querySelector('video[data-mjr-tb="1"]')) return el;
          if (!hasDuration(textOf(el))) continue;
          if (el.querySelector('video')) continue;
          var w = el.offsetWidth || 0, h = el.offsetHeight || 0;
          if (w < 240 || h < 100) continue;
          if (!best || (w * h) < (best.offsetWidth * best.offsetHeight)) best = el;
        }
        return best;
      }
      function hasAppNag(el) {
        var t = textOf(el);
        return t.indexOf('Putar di dalam App') !== -1 || t.indexOf('Unduh TeraBox') !== -1 || t.indexOf('Download TeraBox') !== -1 || t.indexOf('Buka App') !== -1 || t.indexOf('Lihat di TeraBox') !== -1 || t.indexOf('Buka di Aplikasi') !== -1 || t.indexOf('Lihat di Aplikasi') !== -1 || t.indexOf('Open in App') !== -1 || t.indexOf('Open in the App') !== -1 || t.indexOf('Get the App') !== -1 || t.indexOf('Download the App') !== -1 || t.indexOf('Download Our App') !== -1 || t.indexOf('Install the App') !== -1 || t.indexOf('Install Our App') !== -1 || t.indexOf('Unduh Aplikasi') !== -1 || t.indexOf('Download Aplikasi') !== -1 || t.indexOf('Install Aplikasi') !== -1 || t.indexOf('Lanjutkan di Aplikasi') !== -1 || t.indexOf('Continue in the App') !== -1 || t.indexOf('Buka Aplikasi') !== -1;
      }
      // v1.2.29: JANGAN paksa kontrol native ke video yang halamannya
      // sudah menggambar kontrolnya sendiri (YouTube dkk). WebKit
      // menggambar kontrol native (play/scrubber/waktu) DI ATAS kontrol
      // kustom halaman begitu `controls = true` — hasilnya kontrol dobel:
      // dua scrubber + dua penanda waktu di player yang sama (bukti
      // screenshot YouTube 2026-12-09). Aturan umum, tanpa cek host:
      // wadah bernama player/control (atau saudara video bernama begitu)
      // yang berisi tombol terlihat = UI kustom -> kontrol native
      // dimatikan (dan dicabut kalau sudah terlanjur dipasang sweep
      // sebelumnya, supaya sembuh tanpa reload). Video polos tanpa UI
      // kustom tetap diberi kontrol native seperti semula.
      function containerHasPlayerUI(el) {
        var cn = (typeof el.className === 'string' ? el.className : '').toLowerCase();
        var id = (el.id || '').toLowerCase();
        var marker = cn.indexOf('player') >= 0 || id.indexOf('player') >= 0 ||
          cn.indexOf('ytp-') >= 0 || cn.indexOf('vjs-') >= 0 || cn.indexOf('control') >= 0;
        if (!marker) return false;
        var btns = el.querySelectorAll('button, [role="button"]');
        for (var i = 0; i < btns.length && i < 20; i++) {
          try { var cs = window.getComputedStyle(btns[i]); if (cs.display !== 'none' && cs.visibility !== 'hidden') return true; } catch (e2) {}
        }
        return false;
      }
      function hasCustomPlayerUI(v) {
        try {
          var depth = 0, node = v.parentElement;
          while (node && depth < 5) {
            if (containerHasPlayerUI(node)) return true;
            if (node === document.body) break;
            node = node.parentElement; depth++;
          }
          var p = v.parentElement;
          if (p) {
            var kids = p.children;
            for (var k = 0; k < kids.length; k++) {
              if (kids[k] === v) continue;
              if (containerHasPlayerUI(kids[k])) return true;
            }
          }
        } catch (e3) {}
        return false;
      }
      function sweepNags() {
        try {
          var cands = document.querySelectorAll('div, section, button, a');
          for (var i = 0; i < cands.length; i++) {
            var el = cands[i];
            if (!el.isConnected) continue;
            if (el.style.display === 'none') continue;
            if (!hasAppNag(el)) continue;
            if (el.querySelector('video, form, input')) continue;
            if (textOf(el).trim().length > 120) continue;
            var childNag = false;
            var kids = el.querySelectorAll('div, section, button, a');
            for (var k = 0; k < kids.length; k++) {
              if (kids[k] !== el && kids[k].style.display !== 'none' && hasAppNag(kids[k])) { childNag = true; break; }
            }
            if (childNag) continue;
            // v1.1.12: sembunyikan seluruh bar banner, bukan cuma teksnya
            // (teks hilang tapi bar + tombol Unduh tertinggal sebagai
            // kotak kosong). Naik <=2 level selama teks induk <120 dan
            // tidak berisi video/form/input; berhenti di wadah video.
            var bar = el;
            for (var up = 0; up < 2; up++) {
              var p = bar.parentElement;
              if (!p || p === document.body || p === document.documentElement) break;
              if (textOf(p).trim().length > 120) break;
              if (p.querySelector('video, form, input')) break;
              if (p.querySelector('[class*="video"], [class*="player"]')) break;
              var pid = (p.id || '').toLowerCase();
              if (pid === 'app' || pid === 'root' || pid === '__next' || pid === '__nuxt' || pid === 'main') break;
              if (hasVideoExt(textOf(p))) break;
              var pcn = (typeof p.className === 'string' ? p.className : '').toLowerCase();
              if (pcn.indexOf('video') >= 0 || pcn.indexOf('player') >= 0) break;
              bar = p;
            }
            if (inDialog(bar)) continue;
            hideEl(bar);
          }
          var bars = document.querySelectorAll('div, section');
          for (var b = 0; b < bars.length; b++) {
            var be = bars[b];
            if (!be.isConnected) continue;
            if (be.style.display === 'none') continue;
            var bt = textOf(be);
            if (bt.indexOf('Nikmati kontrol kecepatan') < 0) continue;
            if (be.querySelector('video')) continue;
            if (bt.trim().length > 500) continue;
            if (inDialog(be)) continue;
            hideEl(be);
          }
          var videos = document.querySelectorAll('video:not([data-mjr-tb="1"])');
          for (var v = 0; v < videos.length; v++) {
            if (hasCustomPlayerUI(videos[v])) { videos[v].controls = false; videos[v].removeAttribute('controls'); }
            else { videos[v].controls = true; }
          }
        } catch (e) {}
      }
      function hmacHex(key, msg) {
        if (!window.crypto || !crypto.subtle || !window.TextEncoder) return Promise.reject(new Error('no subtle crypto'));
        var enc = new TextEncoder();
        return crypto.subtle.importKey('raw', enc.encode(key), {name: 'HMAC', hash: 'SHA-1'}, false, ['sign']).then(function(k) {
          return crypto.subtle.sign('HMAC', k, enc.encode(msg));
        }).then(function(sig) {
          var bytes = new Uint8Array(sig), hex = '';
          for (var i = 0; i < bytes.length; i++) { var h = bytes[i].toString(16); hex += (h.length === 1 ? '0' : '') + h; }
          return hex;
        });
      }
      // Data file dari state halaman (v1.1.16): shorturlinfo menolak
      // share anonim (errno 2, need verify), tapi halaman pratinjau
      // me-render dari window.__INITIAL_STATE__ yang berisi daftar
      // file + shareid + uk pemilik share. Dipakai sebagai fallback
      // bila API gagal — jalur tryQualities/streamUrl sesudahnya sama.
      function stateInfo() {
        try {
          var st = window.__INITIAL_STATE__;
          if (!st || !st.share) return null;
          var fl = st.share.fileList;
          if (!fl || !fl.length) return null;
          var s = JSON.stringify(st);
          var sid = null; var ukv = null;
          var m = s.match(/\"shareid\": ?([0-9]+)/);
          if (m) sid = m[1];
          var re = /\"uk\": ?([0-9]+)/g;
          var um;
          while ((um = re.exec(s)) !== null) { if (um[1] !== '0') { ukv = um[1]; break; } }
          if (!sid || !ukv) return null;
          return {errno: 0, list: fl, shareid: sid, uk: ukv};
        } catch (e) { return null; }
      }
      function resolveInfo(s) {
        if (info) return Promise.resolve(info);
        var jsT = window.jsToken || '';
        var url = '/api/shorturlinfo?app_id=250528&web=1&channel=dubox&clienttype=0&shorturl=' + encodeURIComponent(s) + '&root=1&scene=' + (jsT ? '&jsToken=' + encodeURIComponent(jsT) : '');
        return fetch(url, {credentials: 'same-origin'}).then(function(r) { return r.json(); }).then(function(j) {
          if (j && j.errno === 0 && j.list) { info = j; return j; }
          var st = stateInfo();
          if (st) { info = st; return st; }
          return null;
        }).catch(function() {
          var st = stateInfo();
          if (st) { info = st; return st; }
          return null;
        });
      }
      function pickFile(list) {
        var bodyText = (document.body && document.body.textContent) || '';
        var videos = [];
        for (var i = 0; i < list.length; i++) {
          var f = list[i];
          if (String(f.isdir) === '1') continue;
          var nm = String(f.server_filename || '').toLowerCase();
          if (nm.indexOf('.mp4') >= 0 || nm.indexOf('.mov') >= 0 || nm.indexOf('.mkv') >= 0 || nm.indexOf('.avi') >= 0 || nm.indexOf('.m4v') >= 0 || nm.indexOf('.webm') >= 0) videos.push(f);
        }
        for (var j = 0; j < videos.length; j++) {
          var head = String(videos[j].server_filename || '').substring(0, 24);
          if (head && bodyText.indexOf(head) >= 0) return videos[j];
        }
        return videos.length ? videos[0] : null;
      }
      function streamUrl(file, shareid, uk, quality, ct) {
        var ts = String(Math.floor(Date.now() / 1000));
        var bid = cookieVal('browserid');
        if (!bid) return Promise.reject(new Error('no browserid'));
        var jsT = window.jsToken || '';
        return hmacHex(HMAC_KEY, ct + 'dubox' + bid + ts).then(function(sign) {
          return location.protocol + '//' + location.host + '/share/streaming.m3u8?uk=' + uk + '&shareid=' + shareid + '&type=' + quality + '&fid=' + file.fs_id + '&sign=' + sign + '&timestamp=' + ts + '&esl=1&isplayer=1&ehps=1&clienttype=' + ct + '&app_id=250528&web=1&channel=dubox&jsToken=' + encodeURIComponent(jsT);
        });
      }
      function probe(url) {
        return fetch(url, {credentials: 'same-origin'}).then(function(r) { return r.text(); }).then(function(t) {
          return t.indexOf('#EXTM3U') === 0;
        }).catch(function() { return false; });
      }
      function tryQualities(j, file, box, qi, ct) {
        if (qi >= QUALITIES.length) {
          if (ct === '0') return tryQualities(j, file, box, 0, '5');
          return Promise.reject(new Error('no quality'));
        }
        return streamUrl(file, j.shareid, j.uk, QUALITIES[qi], ct).then(function(url) {
          return probe(url).then(function(ok) {
            if (ok) { injectVideo(box, url, j, file, qi, ct); return; }
            return tryQualities(j, file, box, qi + 1, ct);
          });
        }).catch(function(e) {
          if (e && e.message && (e.message.indexOf('browserid') >= 0 || e.message.indexOf('subtle') >= 0)) throw e;
          return tryQualities(j, file, box, qi + 1, ct);
        });
      }
      function injectVideo(box, url, j, file, qi, ct) {
        var v = document.createElement('video');
        v.setAttribute('data-mjr-tb', '1');
        v.src = url;
        v.controls = true;
        v.playsInline = true;
        v.preload = 'metadata';
        v.style.cssText = 'position:absolute;top:0;left:0;width:100%;height:100%;object-fit:contain;background:#000;display:block;z-index:5;';
        if (box.style.position === '' || box.style.position === 'static') box.style.position = 'relative';
        box.appendChild(v);
        current = {box: box, j: j, file: file, qi: qi, ct: ct};
        v.addEventListener('error', function() {
          if (!v.isConnected) return;
          var next = current;
          if (!next) return;
          current = null;
          if (v.parentNode) v.parentNode.removeChild(v);
          busy = true;
          tryQualities(next.j, next.file, next.box, next.qi + 1, next.ct).catch(function() {}).then(function() { busy = false; });
        });
      }
      function tryInject() {
        if (!isTerabox) return;
        if (busy) return;
        if (document.readyState !== 'complete') return;
        if (document.querySelector('video[data-mjr-tb="1"]')) return;
        var box = findPreviewBox();
        if (!box) return;
        var s = getSurl();
        if (!s) return;
        if (s !== infoSurl) { infoSurl = s; infoFails = 0; info = null; }
        if (infoFails >= 3) return;
        busy = true;
        resolveInfo(s).then(function(j) {
          if (!j) { infoFails++; busy = false; return; }
          var file = pickFile(j.list || []);
          if (!file) { busy = false; return; }
          return tryQualities(j, file, box, 0, '0').then(function() { busy = false; }).catch(function() { busy = false; });
        }).catch(function() { infoFails++; busy = false; });
      }
      var AD_SELECTORS = '.ad-container, .ad-box, .ad-mask, .ad-more, .ad-crumbs, .ad-eggplant, .ad-direct, .ad-btn, .adS, .top-tooltip-upload-mask, .adsbygoogle, ins.adsbygoogle, [id^="google_ads"], [id*="google_ads"], [class*="advertisement"], [id*="advertisement"], [class*="sponsored"], [id*="sponsored"], [aria-label*="Advertisement"], [aria-label*="Iklan"], [class^="ad-"], [class*=" ad-"], [class^="ads-"], [class*=" ads-"], [id^="ad-"], [id*="taboola"], [class*="taboola"], [id*="outbrain"], [class*="outbrain"], iframe[src*="doubleclick"], iframe[src*="googlesyndication"], iframe[src*="taboola"], iframe[src*="outbrain"]';
      // Selector jebakan substring: HANYA aman di Terabox. Di web lain mereka
      // cocok dengan UI asli — [class*="ader-"] cocok dengan semua class
      // "header-*" (header GitHub hilang), [class*="ading-"] cocok dengan
      // "leading-*" Tailwind (nav + konten Vidio hilang), [class*="recommend"]
      // cocok dengan section "Recommended" yang sah. (v1.1.1)
      var TB_AD_SELECTORS = '[class*="ading-"], [class*="ader-"], [class*="recommend"], [class*="btns-box"]';
      var PROMO_PHRASES = ['Bagikan dan dapatkan banyak uang', 'Premium Exclusive 50% OFF', 'Premium 50% OFF', 'Analisis Cerdas AI', 'Harap simpan terlebih dahulu, lalu putar video lengkapnya.', 'Pindai kode QR dengan ponsel Anda untuk melihat', 'Klien PC', 'Rekomendasi', 'Recommended', 'Recommended for you', 'You may also like', 'You might also like', 'Yang mungkin Anda suka', 'Video terkait', 'Related videos', 'Related articles', 'Artikel terkait', 'Lihat juga'];
      var MODAL_PHRASES = ['Unduh TeraBox', 'Download TeraBox', 'Buka App', 'Premium', 'Unggah', 'upload', 'Get the App', 'Open in App', 'Download the App', 'Install the App', 'Download Our App', 'Install Our App', 'Unduh Aplikasi', 'Install Aplikasi', 'Buka di Aplikasi', 'Berlangganan'];
      function inDialog(el) {
        // Pengaman v1.1.2: elemen di dalam <dialog> (atau role="dialog") tidak boleh
        // disembunyikan — dialog adalah menu/popup milik situs (mis. drawer navigasi
        // GitHub: logo + tombol tutup + Home/Feed hilang di v1.1.1 padahal selector
        // ader-/ading- sudah diperbaiki; penyebab pastinya class drawer yang tidak
        // bisa dibaca, jadi lindungi semua isi dialog apa pun class-nya).
        var n = el;
        while (n) {
          if (!n.tagName) return false;
          if (n.tagName.toUpperCase() === 'DIALOG') return true;
          if (n.getAttribute && (n.getAttribute('role') || '') === 'dialog') return true;
          n = n.parentElement;
        }
        return false;
      }
      function hideEl(el) {
        if (!el || !el.style || el.style.display === 'none') return;
        // Pengaman: chrome halaman (header/nav/sidebar) tidak boleh disembunyikan
        // oleh cleanup apa pun — ini yang bikin header GitHub hilang di v1.1.0.
        if (inDialog(el)) return;
        var tag = (el.tagName || '').toUpperCase();
        if (tag === 'HEADER' || tag === 'NAV' || tag === 'MAIN' || tag === 'BODY' || tag === 'HTML') return;
        var role = (el.getAttribute && el.getAttribute('role')) || '';
        if (role === 'banner' || role === 'navigation' || role === 'main') return;
        // Pengaman akar aplikasi (v1.1.10): jangan pernah sembunyikan
        // wadah root SPA atau wadah berisi banyak teks — saat React baru
        // me-render, walk-up promo bisa mencapai #app selagi teksnya
        // masih sedikit, dan seluruh halaman hilang (Terabox: #app
        // tampil:none padahal isinya sudah ter-render).
        var eid = (el.id || '').toLowerCase();
        if (eid === 'app' || eid === 'root' || eid === '__next' || eid === '__nuxt' || eid === 'main') return;
        // v1.1.12: elemen injeksi MJR Browser sendiri (tombol share, video
        // injeksi) tidak boleh disembunyikan oleh sweep halaman.
        if ((el.id || '').indexOf('mjr-') === 0) return;
        // v1.1.12: anak langsung wadah root aplikasi tidak boleh
        // disembunyikan. Diagnosa HP #2: anak #app (DIV tanpa class)
        // display:none sehingga halaman video Terabox putih padahal
        // isinya sudah ter-render (837 karakter + wadah video).
        try {
          var par = el.parentElement;
          if (par) { var pid2 = (par.id || '').toLowerCase(); if (pid2 === 'app' || pid2 === 'root' || pid2 === '__next' || pid2 === '__nuxt' || pid2 === 'main') return; }
        } catch (eP) {}
        // Pengaman video (v1.1.12): wadah pemutar video tidak boleh
        // disembunyikan. Di halaman video Terabox, sweep bisa jalan
        // sebelum React me-mount <video>, lalu walk-up promo mencapai
        // wadah tampilan video selagi teksnya masih sedikit dan halaman
        // jadi kosong. hideEl satu-satunya pintu sembunyi, jadi semua
        // jalur (selector, promo, modal, nag) terlindungi di sini.
        try {
          if (el.querySelector && el.querySelector('video')) return;
          if (el.querySelector && el.querySelector('[class*="video"], [class*="player"], [id*="video"], [id*="player"]')) return;
          var ecn = (typeof el.className === 'string' ? el.className : '').toLowerCase();
          var eid2 = (el.id || '').toLowerCase();
          if (ecn.indexOf('video') >= 0 || ecn.indexOf('player') >= 0 || eid2.indexOf('video') >= 0 || eid2.indexOf('player') >= 0) return;
          if (el.querySelector && el.querySelector('a[href*="surl="]')) return;
          if (hasVideoExt(textOf(el))) return;
        } catch (eV) {}
        // Pengaman daftar (v1.1.13): wadah berisi konten interaktif
        // tidak boleh disembunyikan. Di halaman daftar Terabox, mode
        // pilih (Pilih Semua) me-render ulang daftar; sweep 1 detik
        // bisa menangkap wadahnya selagi teksnya masih sedikit dan
        // halaman jadi kosong. Daftar selalu berisi input (checkbox)
        // dan puluhan turunan - kartu promo/iklan tidak.
        try {
          if (el.querySelector && el.querySelector('input, form, select, textarea')) return;
          if (el.querySelectorAll && el.querySelectorAll('*').length > 40) return;
        } catch (eL) {}
        try { if (textOf(el).trim().length > 500) return; } catch (eT) {}
        el.style.display = 'none';
      }
      function hasVideoExt(t) { var x = (t || '').trim().toLowerCase(); return x.indexOf('.mp4') >= 0 || x.indexOf('.mov') >= 0 || x.indexOf('.mkv') >= 0 || x.indexOf('.avi') >= 0 || x.indexOf('.m4v') >= 0 || x.indexOf('.webm') >= 0; }
      function isGuardedAncestor(el) {
        if (el.querySelector('video')) return true;
        if (el.querySelector('[class*="video"], [class*="player"], [id*="video"], [id*="player"]')) return true;
        var gcn = (typeof el.className === 'string' ? el.className : '').toLowerCase();
        var gid = (el.id || '').toLowerCase();
        if (gcn.indexOf('video') >= 0 || gcn.indexOf('player') >= 0 || gid.indexOf('video') >= 0 || gid.indexOf('player') >= 0) return true;
        if (el.querySelector('a[href*="surl="]')) return true;
        if (el.querySelector('input, form')) return true;
        if (hasVideoExt(textOf(el))) return true;
        var btns = el.querySelectorAll('button, a');
        for (var i = 0; i < btns.length; i++) { var b = (btns[i].textContent || '').trim(); if (b === 'Masuk' || b === 'Simpan Ke TeraBox') return true; }
        for (var k = 0; k < PROMO_PHRASES.length; k++) { if (textOf(el).indexOf(PROMO_PHRASES[k]) >= 0) return false; }
        for (var j = 0; j < btns.length; j++) { var c = (btns[j].textContent || '').trim(); if (c === 'Unduh') return true; }
        return false;
      }
      function hidePromoCard(smallest) {
        var el = smallest;
        for (var up = 0; up < 3; up++) {
          var p = el.parentElement;
          if (!p || p === document.body || p === document.documentElement) break;
          if (textOf(p).trim().length > 600) break;
          if (isGuardedAncestor(p)) break;
          el = p;
        }
        if (el.querySelector && el.querySelector('video')) {
          if (smallest.querySelector && smallest.querySelector('video')) return;
          hideEl(smallest);
          return;
        }
        hideEl(el);
      }
      function sweepClean() {
        try {
          var sel = isTerabox ? AD_SELECTORS + ', ' + TB_AD_SELECTORS : AD_SELECTORS;
          var ads = document.querySelectorAll(sel);
          for (var i = 0; i < ads.length; i++) hideEl(ads[i]);
          var cands = document.querySelectorAll('div, section, button, a, span, p, h1, h2, h3');
          var best = {};
          for (var j = 0; j < cands.length; j++) {
            var el = cands[j];
            if (!el.isConnected) continue;
            if (el.style.display === 'none') continue;
            var t = textOf(el);
            if (!t) continue;
            for (var k = 0; k < PROMO_PHRASES.length; k++) {
              var ph = PROMO_PHRASES[k];
              if (t.indexOf(ph) < 0) continue;
              if (hasVideoExt(t) && t.trim().length < 200) continue;
              var cur = best[ph];
              if (!cur || t.trim().length < textOf(cur).trim().length || (t.trim().length === textOf(cur).trim().length && el.querySelectorAll('*').length < cur.querySelectorAll('*').length)) best[ph] = el;
            }
          }
          for (var m = 0; m < PROMO_PHRASES.length; m++) {
            var b = best[PROMO_PHRASES[m]];
            if (b) hidePromoCard(b);
          }
          var mods = document.querySelectorAll('[class*="modal"], [class*="Modal"], [class*="popup"], [class*="Popup"]');
          for (var n = 0; n < mods.length; n++) {
            var me = mods[n];
            if (!me.isConnected) continue;
            if (me.style.display === 'none') continue;
            if (me.querySelector('video[data-mjr-tb="1"]')) continue;
            var mt = textOf(me);
            var hit = false;
            for (var q = 0; q < MODAL_PHRASES.length; q++) { if (mt.indexOf(MODAL_PHRASES[q]) >= 0) { hit = true; break; } }
            if (hit) hideEl(me);
          }
        } catch (e) {}
      }
      // Teks TERLIHAT (v1.1.15): innerText hanya menghitung teks yang
      // benar-benar ter-render; textContent ikut menghitung teks di
      // elemen tersembunyi (display:none / collapse). Di MediaFire,
      // DLExtraInfo punya 1570 karakter textContent yang tidak tampil
      // di layar - pakai innerText supaya wadah seperti itu ikut
      // terlipat, bukan menahan tinggi halaman.
      function visibleText(el) {
        try {
          if (typeof el.innerText === 'string') return el.innerText;
        } catch (e) {}
        return textOf(el);
      }
      // Iframe iklan (v1.1.15): slot iklan kosong berisi satu iframe
      // (Google AdSense dsb) - iframe-nya tetap ada walau iklannya
      // diblokir, jadi guard iframe lama membuat marked:0 di MediaFire.
      // Iframe iklan/ kosong tidak menghalangi lipat; iframe lain
      // (mis. embed video) tetap melindungi wadahnya.
      function isAdFrame(fr) {
        var s = (fr.getAttribute('src') || '').toLowerCase();
        if (!s || s.indexOf('about:blank') === 0) return true;
        return s.indexOf('doubleclick') >= 0 || s.indexOf('googlesyndication') >= 0 || s.indexOf('googleads') >= 0 || s.indexOf('adsystem') >= 0 || s.indexOf('taboola') >= 0 || s.indexOf('outbrain') >= 0;
      }
      // Lipat ruang kosong (v1.1.14, semua web; v1.1.15: teks terlihat
      // + pengecualian iframe iklan): wadah tinggi yang benar-benar
      // kosong (tanpa teks terlihat, tanpa media/kontrol/tautan)
      // menahan tinggi halaman - biasanya slot iklan yang gagal muat -
      // sehingga footer (mis. COMPANY di MediaFire) terdorong jauh ke
      // bawah. Dilipat hanya setelah terlihat kosong 2 sweep
      // berturut-turut (konten telat ~1 detik aman).
      function collapseEmptyGaps() {
        try {
          var els = document.querySelectorAll('div, section, article, aside');
          for (var i = 0; i < els.length; i++) {
            var el = els[i];
            if (!el.isConnected || el.style.display === 'none') continue;
            var tag = (el.tagName || '').toUpperCase();
            if (tag === 'MAIN' || tag === 'HEADER' || tag === 'NAV' || tag === 'FOOTER') continue;
            var eid = (el.id || '').toLowerCase();
            if (eid === 'app' || eid === 'root' || eid === '__next' || eid === '__nuxt' || eid === 'main') continue;
            if ((el.id || '').indexOf('mjr-') === 0) continue;
            try {
              var par = el.parentElement;
              if (par) { var pid = (par.id || '').toLowerCase(); if (pid === 'app' || pid === 'root' || pid === '__next' || pid === '__nuxt' || pid === 'main') continue; }
            } catch (eP) {}
            var r = el.getBoundingClientRect();
            if (r.height < 200 || r.width < 200) continue;
            var t = visibleText(el).trim();
            if (t.length > 0) continue;
            if (el.querySelector('img, video, input, button, select, textarea, a[href], canvas')) continue;
            var frs = el.querySelectorAll('iframe');
            var hasRealFrame = false;
            for (var f = 0; f < frs.length; f++) { if (!isAdFrame(frs[f])) { hasRealFrame = true; break; } }
            if (hasRealFrame) continue;
            var ecn = (typeof el.className === 'string' ? el.className : '').toLowerCase();
            if (ecn.indexOf('video') >= 0 || ecn.indexOf('player') >= 0) continue;
            var svgs = el.querySelectorAll('svg');
            var bigSvg = false;
            for (var s = 0; s < svgs.length; s++) { try { if (svgs[s].getBoundingClientRect().height > 50) { bigSvg = true; break; } } catch (eS) {} }
            if (bigSvg) continue;
            if (el.getAttribute('data-mjr-empty') === '1') {
              el.style.display = 'none';
              el.removeAttribute('data-mjr-empty');
            } else {
              el.setAttribute('data-mjr-empty', '1');
            }
          }
        } catch (e) {}
      }
      // Pangkas min-height sisa (v1.1.15): wadah yang min-height-nya
      // (mis. 800/1340/1260px di MediaFire) memaksa ruang kosong di
      // bawah konten terakhir yang terlihat. Hanya bila konten
      // terlihat menempel di atas (celah atas <=120px) dan ada celah
      // bawah >=200px - wadah flex/grid yang memusatkan konten
      // (tengah vertikal) tidak disentuh. Tidak menyembunyikan apa
      // pun, hanya menghapus tinggi minimum yang memaksa.
      function trimTrailingMinHeight() {
        try {
          var els = document.querySelectorAll('div, section, article, aside, main');
          for (var i = 0; i < els.length; i++) {
            var el = els[i];
            if (!el.isConnected || el.style.display === 'none') continue;
            if (el.getAttribute('data-mjr-minh') === '1') continue;
            var tag = (el.tagName || '').toUpperCase();
            if (tag === 'HEADER' || tag === 'NAV' || tag === 'FOOTER') continue;
            var eid = (el.id || '').toLowerCase();
            if (eid === 'app' || eid === 'root' || eid === '__next' || eid === '__nuxt' || eid === 'main') continue;
            if ((el.id || '').indexOf('mjr-') === 0) continue;
            try {
              var par = el.parentElement;
              if (par) { var pid = (par.id || '').toLowerCase(); if (pid === 'app' || pid === 'root' || pid === '__next' || pid === '__nuxt' || pid === 'main') continue; }
            } catch (eP) {}
            var cs;
            try { cs = getComputedStyle(el); } catch (eC) { continue; }
            var mhRaw = (cs.minHeight || '');
            var mh = 0;
            if (mhRaw.indexOf('vh') >= 0) mh = parseFloat(mhRaw) * ((window.innerHeight || 800) / 100);
            else mh = parseFloat(mhRaw) || 0;
            if (mh < 200) continue;
            var disp = (cs.display || '');
            if (disp === 'flex' || disp === 'grid') {
              var jc = (cs.justifyContent || '');
              var ai = (cs.alignItems || '');
              if (jc.indexOf('center') >= 0 || ai.indexOf('center') >= 0) continue;
            }
            var pos = (cs.position || '');
            if (pos === 'absolute' || pos === 'fixed') continue;
            var r = el.getBoundingClientRect();
            if (r.height < 200 || r.width < 200) continue;
            if (visibleText(el).trim().length === 0) continue;
            var firstTop = Infinity, lastBottom = -Infinity, found = false;
            var all = el.querySelectorAll('*');
            for (var k = 0; k < all.length; k++) {
              var d = all[k];
              var dr = d.getBoundingClientRect();
              if (dr.height <= 0 || dr.width <= 0) continue;
              var dt = (d.tagName || '').toUpperCase();
              var isMedia = dt === 'IMG' || dt === 'VIDEO' || dt === 'CANVAS' || dt === 'BUTTON' || dt === 'INPUT' || dt === 'SELECT' || dt === 'TEXTAREA';
              if (dt === 'IFRAME') { if (!isAdFrame(d)) isMedia = true; else continue; }
              if (!isMedia) {
                if (d.children.length > 0) continue;
                var dt2 = '';
                try { dt2 = (typeof d.innerText === 'string' ? d.innerText : (d.textContent || '')).trim(); } catch (eT) {}
                if (dt2.length === 0) continue;
              }
              found = true;
              if (dr.top < firstTop) firstTop = dr.top;
              if (dr.bottom > lastBottom) lastBottom = dr.bottom;
            }
            if (!found) continue;
            if (firstTop - r.top > 120) continue;
            if (r.bottom - lastBottom < 200) continue;
            el.style.minHeight = '0px';
            el.setAttribute('data-mjr-minh', '1');
          }
        } catch (e) {}
      }
      var AD_URL_PARTS = ['doubleclick', 'googlesyndication', 'taboola', 'outbrain', 'adnxs', 'criteo', 'adsrvr', 'moatads', 'scorecardresearch', 'amazon-adsystem'];
      var genericDone = null;
      function isDigits(s) { if (!s || s.length === 0 || s.length > 3) return false; for (var i = 0; i < s.length; i++) { var c = s.charCodeAt(i); if (c < 48 || c > 57) return false; } return true; }
      function isDurationToken(tok) { var p = tok.split(':'); if (p.length !== 2 && p.length !== 3) return false; for (var i = 0; i < p.length; i++) { if (!isDigits(p[i])) return false; } return parseInt(p[p.length - 1], 10) < 60; }
      function hasDurationToken(t) { var toks = (t || '').split(' '); for (var i = 0; i < toks.length; i++) { var tok = toks[i].split('|').join('').split(',').join('').trim(); if (isDurationToken(tok)) return true; } return false; }
      function isBadUrl(u) { var l = (u || '').toLowerCase(); for (var i = 0; i < AD_URL_PARTS.length; i++) { if (l.indexOf(AD_URL_PARTS[i]) >= 0) return true; } return false; }
      function normUrl(u) { u = (u || '').trim(); if (u.indexOf('//') === 0) u = location.protocol + u; return u; }
      function isVideoUrl(u) {
        if (!u || u.indexOf('http') !== 0) return false;
        if (isBadUrl(u)) return false;
        if (u.indexOf('.m3u8') >= 0) return true;
        var base = u.split('?')[0].split('#')[0].toLowerCase();
        return base.indexOf('.mp4') === base.length - 4 || base.indexOf('.mov') === base.length - 4 || base.indexOf('.m4v') === base.length - 4;
      }
      function scanChunk(p, m3u8s, mp4s) {
        p = normUrl(p);
        if (p.indexOf('http') !== 0) return;
        if (!isVideoUrl(p)) return;
        if (p.indexOf('.m3u8') >= 0) { if (m3u8s.indexOf(p) < 0) m3u8s.push(p); }
        else if (mp4s.indexOf(p) < 0) mp4s.push(p);
      }
      function collectStreamUrls() {
        var out = [];
        function add(u) { u = normUrl(u); if (!isVideoUrl(u)) return; if (out.indexOf(u) >= 0) return; out.push(u); }
        var metas = document.querySelectorAll('meta[property="og:video"], meta[property="og:video:url"], meta[property="og:video:secure_url"], meta[name="twitter:player:stream"]');
        for (var j = 0; j < metas.length; j++) add(metas[j].getAttribute('content') || '');
        var m3u8s = [], mp4s = [];
        var scripts = document.querySelectorAll('script');
        for (var k = 0; k < scripts.length; k++) {
          var txt = scripts[k].textContent || '';
          if (!txt) continue;
          var c1 = txt.split('"');
          for (var a = 0; a < c1.length; a++) scanChunk(c1[a], m3u8s, mp4s);
          var c2 = txt.split("'");
          for (var b = 0; b < c2.length; b++) scanChunk(c2[b], m3u8s, mp4s);
        }
        for (var m = 0; m < m3u8s.length; m++) add(m3u8s[m]);
        for (var n = 0; n < mp4s.length; n++) add(mp4s[n]);
        return out;
      }
      function findGenericPreviewBox() {
        var els = document.querySelectorAll('div, section');
        var best = null;
        for (var i = 0; i < els.length; i++) {
          var el = els[i];
          if (el.querySelector('video')) continue;
          if (!hasDurationToken(textOf(el))) continue;
          var w = el.offsetWidth || 0, h = el.offsetHeight || 0;
          if (w < 240 || h < 100) continue;
          var t = textOf(el);
          var hasPoster = !!el.querySelector('img');
          var hasNag = hasAppNag(el);
          var hasPlay = t.indexOf('Play') >= 0 || t.indexOf('Putar') >= 0 || t.indexOf('▶') >= 0;
          if (!hasPoster && !hasNag && !hasPlay) continue;
          if (!best || (w * h) < (best.offsetWidth * best.offsetHeight)) best = el;
        }
        return best;
      }
      function injectGenericVideo(box, urls, idx) {
        if (idx >= urls.length) return;
        var v = document.createElement('video');
        v.setAttribute('data-mjr-tb', '1');
        v.src = urls[idx];
        v.controls = true;
        v.playsInline = true;
        v.preload = 'metadata';
        v.style.cssText = 'position:absolute;top:0;left:0;width:100%;height:100%;object-fit:contain;background:#000;display:block;z-index:5;';
        if (box.style.position === '' || box.style.position === 'static') box.style.position = 'relative';
        box.appendChild(v);
        v.addEventListener('error', function() {
          if (!v.isConnected) return;
          if (v.parentNode) v.parentNode.removeChild(v);
          injectGenericVideo(box, urls, idx + 1);
        });
      }
      function tryInjectGeneric() {
        if (isTerabox) return;
        if (document.readyState !== 'complete') return;
        if (document.querySelector('video[data-mjr-tb="1"]')) return;
        var box = findGenericPreviewBox();
        if (!box) { genericDone = null; return; }
        if (genericDone === box) return;
        var urls = collectStreamUrls();
        if (!urls.length) return;
        genericDone = box;
        injectGenericVideo(box, urls, 0);
      }
      // v1.1.12: tombol share ke downloader Terabox. Muncul di halaman
      // share (URL bersurl atau /s/), kanan-atas di bawah pil alamat
      // (bukan bawah, supaya script lift tidak mengangkatnya). Ketuk ->
      // URL halaman dikirim ke native (mjrTeraboxShare) -> downloader
      // Terabox terbuka dengan link sudah terisi.
      function isSharePage() {
        if (!isTerabox) return false;
        var u = location.href || '';
        return u.indexOf('surl=') >= 0 || u.indexOf('/s/') >= 0;
      }
      function ensureShareButton() {
        try {
          var btn = document.getElementById('mjr-tb-share');
          if (!isSharePage()) { if (btn && btn.parentNode) btn.parentNode.removeChild(btn); return; }
          if (btn) return;
          btn = document.createElement('button');
          btn.id = 'mjr-tb-share';
          btn.type = 'button';
          btn.textContent = 'Unduh di MJR Browser';
          btn.style.cssText = 'position:fixed;top:76px;right:12px;z-index:2147483647;padding:10px 14px;border-radius:20px;border:1px solid rgba(255,255,255,0.6);background:rgba(255,255,255,0.85);color:#0b5cff;font-size:14px;font-weight:700;box-shadow:0 4px 16px rgba(0,0,0,0.25);backdrop-filter:blur(12px);-webkit-backdrop-filter:blur(12px);cursor:pointer;';
          btn.addEventListener('click', function() {
            try {
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.mjrTeraboxShare) {
                window.webkit.messageHandlers.mjrTeraboxShare.postMessage({ url: location.href });
              }
            } catch (e) {}
          });
          (document.body || document.documentElement).appendChild(btn);
        } catch (e) {}
      }
      function sweepLight() { sweepNags(); }
      function sweepFull() {
        sweepNags();
        sweepClean();
        collapseEmptyGaps();
        trimTrailingMinHeight();
        ensureShareButton();
        tryInjectGeneric();
        if (current) {
          var head = String(current.file.server_filename || '').substring(0, 24);
          var bodyText = (document.body && document.body.textContent) || '';
          if (head && bodyText.indexOf(head) < 0) {
            var old = document.querySelector('video[data-mjr-tb="1"]');
            if (old && old.parentNode) old.parentNode.removeChild(old);
            current = null;
          }
        }
        tryInject();
      }
      try {
        var obs = new MutationObserver(function() {
          if (sweepTimer) return;
          sweepTimer = setTimeout(function() { sweepTimer = null; sweepLight(); }, 400);
        });
        obs.observe(document.documentElement, { childList: true, subtree: true });
      } catch (e) {}
      sweepFull();
      setInterval(sweepFull, 1000);
    })()
    """

    /// Google search AI Overview: the "Tampilkan lainnya" expander
    /// pill is Google's own control, positioned by Google over the
    /// collapsed summary, so it can cover the summary text. This
    /// self-gated script moves the pill (or its label-only wrapper)
    /// to just below the overview card and restyles it as a centred
    /// static row, so it no longer overlaps the text. The tap still
    /// expands the summary in place: the element is only moved
    /// inside the same document. The summary fade itself is
    /// Google's collapsed-state design and is left alone. Google
    /// re-renders the card on scroll and can put the pill back or
    /// restyle it, so the script keeps re-asserting the moved pill
    /// (priority styles, plus a cheap scroll-path position check)
    /// instead of touching it once and never again.
    static let googleAIOverviewScript = """
    (function() {
      if (window.__mjrGoogleAiFix) return;
      window.__mjrGoogleAiFix = true;
      var host = (location.hostname || '').toLowerCase();
      var g = host.indexOf('google.');
      if (g < 0) return;
      if (g !== 0 && host.charAt(g - 1) !== '.') return;
      var MARK = 'data-mjr-ai-tidy';
      var LABELS = ['Tampilkan lainnya', 'Show more', 'Tampilkan lebih banyak', 'Lihat lainnya', 'Show less', 'Tampilkan lebih sedikit'];
      var savedCard = null;
      var savedPill = null;
      var lastScrollFix = 0;
      function labelOf(el) {
        var t = (el.textContent || '').trim();
        if (t.length === 0 || t.length > 30) return false;
        for (var i = 0; i < LABELS.length; i++) {
          var lab = LABELS[i];
          if (t === lab) return true;
          if (t.indexOf(lab) === 0 && t.length <= lab.length + 3) return true;
        }
        return false;
      }
      function overviewCard(el) {
        var node = el.parentElement;
        var hops = 0;
        while (node && hops < 10) {
          var t = node.textContent || '';
          if (t.length < 8000 && (t.indexOf('Ringkasan AI') >= 0 || t.indexOf('AI Overview') >= 0)) return node;
          node = node.parentElement;
          hops++;
        }
        return null;
      }
      // Styles with priority, so Google re-applying its own overlay
      // styles on scroll does not win the cascade back.
      function stylePill(node) {
        var s = node.style;
        s.setProperty('position', 'static', 'important');
        s.setProperty('display', 'block', 'important');
        s.setProperty('width', 'max-content', 'important');
        s.setProperty('margin', '12px auto 4px auto', 'important');
        s.setProperty('top', 'auto', 'important');
        s.setProperty('left', 'auto', 'important');
        s.setProperty('right', 'auto', 'important');
        s.setProperty('bottom', 'auto', 'important');
        s.setProperty('transform', 'none', 'important');
        s.setProperty('z-index', 'auto', 'important');
        s.setProperty('text-align', 'center', 'important');
      }
      function placeAfterCard(node, card) {
        if (!card.parentNode) return false;
        if (card.nextSibling === node) return false;
        card.parentNode.insertBefore(node, card.nextSibling);
        return true;
      }
      // Cheap scroll-path check: only the saved pill's position, no
      // full page scan, so scrolling stays smooth.
      function reaffirm() {
        try {
          if (!savedPill || !savedPill.isConnected) return false;
          if (!savedCard || !savedCard.isConnected) return false;
          var moved = placeAfterCard(savedPill, savedCard);
          if (moved) stylePill(savedPill);
          return moved;
        } catch (e) {}
        return false;
      }
      function tidy() {
        try {
          // Google re-renders the card on scroll and can put the pill
          // back inside it or restyle it, so re-assert the moved pill
          // on every pass instead of skipping marked nodes once.
          if (savedPill && savedPill.isConnected && savedCard && savedCard.isConnected) {
            placeAfterCard(savedPill, savedCard);
            stylePill(savedPill);
          }
          var cands = document.querySelectorAll('button, a, div, span, [role="button"]');
          for (var i = 0; i < cands.length; i++) {
            var el = cands[i];
            if (!el.isConnected) continue;
            if (el === savedPill) continue;
            if (!labelOf(el)) continue;
            if (el.querySelectorAll('*').length > 4) continue;
            var card = overviewCard(el);
            if (!card) continue;
            var node = el;
            var parent = el.parentElement;
            if (parent && parent !== card && parent.querySelectorAll('*').length <= 2) {
              var pt = (parent.textContent || '').trim();
              var et = (el.textContent || '').trim();
              if (pt === et) node = parent;
            }
            if (node === savedPill) continue;
            node.setAttribute(MARK, '1');
            placeAfterCard(node, card);
            stylePill(node);
            savedCard = card;
            savedPill = node;
          }
        } catch (e) {}
      }
      function onScroll() {
        var now = Date.now();
        if (now - lastScrollFix < 200) return;
        lastScrollFix = now;
        reaffirm();
      }
      try {
        var obs = new MutationObserver(function() { tidy(); });
        obs.observe(document.documentElement, { childList: true, subtree: true });
      } catch (e) {}
      try { window.addEventListener('scroll', onScroll, true); } catch (e2) {}
      tidy();
      setInterval(tidy, 1000);
    })()
    """

    static let adOverlayRemoverScript = """
    (function() {
      if (window.__mjrAdRemover) return;
      window.__mjrAdRemover = true;
      try {
        if (!window.adsbygoogle) window.adsbygoogle = [];
        window.adsbygoogle.push = function() {};
      } catch (e) {}
      try {
        // Neuter click-driven popups at the source: pages (SnapSave
        // included) arm a global click listener that calls window.open()
        // to an ad host. The stub drops ad-host opens and delegates
        // everything else to the real window.open, so legit popups
        // (OAuth, help windows) keep working.
        var _mjrOpen = window.open;
        window.open = function(url) {
          try {
            if (AD_SRC.test(String(url || ''))) return null;
          } catch (e2) {}
          return _mjrOpen.apply(window, arguments);
        };
      } catch (e) {}
      var AD_SRC = /(doubleclick|googlesyndication|googleadservices|adservice\\.google|googletagservices|pagead|adsbygoogle|adsterra|monetag|propellerads|popads|exoclick|adcash)/i;
      function srcOf(el) {
        return (el.getAttribute && (el.getAttribute('src') || '')) + ' ' +
               (el.getAttribute && (el.getAttribute('data-src') || '')) + ' ' +
               (el.id || '') + ' ' + (el.getAttribute && (el.getAttribute('name') || '')) + ' ' +
               (el.getAttribute && (el.getAttribute('title') || ''));
      }
      function isAdNode(el) {
        if (!el || !el.tagName) return false;
        var tag = el.tagName.toLowerCase();
        if (tag === 'ins' && el.className && /(^|\\s)adsbygoogle(\\s|$)/.test(el.className)) return true;
        if (el.hasAttribute && el.hasAttribute('data-ad-client')) return true;
        if (tag === 'iframe' && (AD_SRC.test(srcOf(el)) || /advertisement/i.test(srcOf(el)))) return true;
        var idc = ((el.id || '') + ' ' + (el.className || '')).toLowerCase();
        if (/google_ads|aswift_|div-gpt-ad|adsbygoogle/.test(idc)) return true;
        return false;
      }
      function hasAdEvidence(el) {
        try {
          // SnapSave's fake-continue ad IS this text pair: a full-screen
          // overlay whose only content is the illustration plus
          // "Melanjutkan / Unduhan sudah siap" (user-confirmed ad, not
          // the site's real download UI). Treat that pair as ad
          // evidence so the overlay scan below removes it.
          var txt = (el.innerText || '');
          if (txt.indexOf('Unduhan sudah siap') !== -1 && txt.indexOf('Melanjutkan') !== -1) return true;
          if (isAdNode(el)) return true;
          var nodes = el.querySelectorAll('iframe, ins, [data-ad-client]');
          for (var i = 0; i < nodes.length; i++) { if (isAdNode(nodes[i])) return true; }
          var links = el.querySelectorAll('a[href]');
          for (var j = 0; j < links.length; j++) {
            var h = links[j].getAttribute('href') || '';
            if (/adssettings\\.google|aboutads|googlesyndication|doubleclick/i.test(h)) return true;
          }
          var idc = ((el.id || '') + ' ' + (el.className || '')).toLowerCase();
          if (/vignette/.test(idc)) return true;
        } catch (e) {}
        return false;
      }
      // Dialog guard (audit v1.2.46 M9): the same protection the
      // lift script and sweepNags have. A legitimate fullscreen
      // dialog that merely CONTAINS an ad node (or a "vignette"
      // class) must never be permanently removed, and body scroll
      // locks must not be reset for nothing. Checked on the node
      // itself and up to 4 ancestors, so ad nodes inside a dialog
      // are still removable but the dialog itself is not.
      function isDialogLike(el) {
        if (!el || !el.tagName) return false;
        var tag = (el.tagName || '').toUpperCase();
        if (tag === 'DIALOG') return true;
        var role = ((el.getAttribute && el.getAttribute('role')) || '').toLowerCase();
        if (role === 'dialog' || role === 'alertdialog' || role === 'alert') return true;
        if (el.getAttribute && el.getAttribute('aria-modal') === 'true') return true;
        var cn = (typeof el.className === 'string') ? el.className : '';
        if (/(^|\\s)(modal|dialog|popup|popover)(\\s|$)/i.test(cn)) return true;
        var n = el.parentElement;
        for (var d = 0; d < 4 && n; d++) {
          var nr = ((n.getAttribute && n.getAttribute('role')) || '').toLowerCase();
          if ((n.tagName || '').toUpperCase() === 'DIALOG' || nr === 'dialog' || nr === 'alertdialog' || (n.getAttribute && n.getAttribute('aria-modal') === 'true')) return true;
          n = n.parentElement;
        }
        return false;
      }
      function isAppRoot(el) {
        if (!el) return true;
        var rid = (el.id || '').toLowerCase();
        if (rid === 'app' || rid === 'root' || rid === '__next' || rid === '__nuxt' || rid === 'main') return true;
        var rtag = (el.tagName || '').toUpperCase();
        if (rtag === 'MAIN' || rtag === 'BODY' || rtag === 'HTML') return true;
        var rrole = (el.getAttribute && el.getAttribute('role')) || '';
        if (rrole === 'main' || rrole === 'banner' || rrole === 'navigation') return true;
        return false;
      }
      function hideIfLabelOnly(el) {
        try {
          var text = (el.innerText || '').trim().toLowerCase();
          if (text !== 'advertisement' && text !== 'iklan') return;
          if (isDialogLike(el)) return;
          if (el.querySelector('input, button, a[href], form')) return;
          if (isAppRoot(el)) return;
          el.style.display = 'none';
          // Collapse the slot container too: SnapSave's empty Auto Ads
          // slots are a labelled box (grey background + min-height) whose
          // only children are the label and an empty <ins>/iframe. Hiding
          // just the label leaves the visible empty box behind. Walk up
          // to 3 levels, hiding each ancestor that holds only the label
          // (or nothing) plus ad-node/empty children and no real controls.
          var p = el.parentElement;
          for (var depth = 0; depth < 3 && p && p !== document.body; depth++) {
            var ptext = (p.innerText || '').trim().toLowerCase();
            if (ptext !== 'advertisement' && ptext !== 'iklan' && ptext !== '') break;
            if (p.querySelector('input, button, a[href], form')) break;
            var kids = p.children;
            var onlyAdOrEmpty = true;
            for (var ci = 0; ci < kids.length; ci++) {
              var kid = kids[ci];
              var ktext = (kid.innerText || '').trim().toLowerCase();
              var kidIsAd = isAdNode(kid) || kid.style.display === 'none';
              if (!kidIsAd && ktext !== '' && ktext !== 'advertisement' && ktext !== 'iklan') { onlyAdOrEmpty = false; break; }
            }
            if (!onlyAdOrEmpty) break;
            if (isAppRoot(p)) break;
            p.style.display = 'none';
            p = p.parentElement;
          }
        } catch (e) {}
      }
      function collapseEmptyParent(el) {
        try {
          var p = el.parentElement;
          for (var depth = 0; p && depth < 3 && p !== document.body; depth++) {
            var text = (p.innerText || '').trim().toLowerCase();
            var hasControl = !!p.querySelector('input, button, a[href], form');
            var hasOtherAd = false;
            var kids = p.querySelectorAll('iframe, ins, [data-ad-client]');
            hasOtherAd = kids.length > 0;
            if (!hasControl && !hasOtherAd && (text === '' || text === 'advertisement' || text === 'iklan')) {
              var gp = p.parentElement; if (isAppRoot(p)) break; p.style.display = 'none'; p = gp;
            } else break;
          }
        } catch (e) {}
      }
      function removeFakeContinue() {
        try {
          var cands = document.querySelectorAll('div, section, article, main');
          var best = null, bestLen = 1000000000;
          for (var i = 0; i < cands.length; i++) {
            var el = cands[i];
            if (!el.isConnected) continue;
            var t = (el.innerText || '');
            if (t.indexOf('Unduhan sudah siap') === -1 || t.indexOf('Melanjutkan') === -1) continue;
            if (el.querySelector('form, input, textarea, video')) continue;
            if (el.querySelector('a[href*="facebook"], a[href*="fbcdn"], a[download]')) continue;
            var rest = t.replace(/Melanjutkan/g, '').replace(/Unduhan sudah siap/g, '').replace(/Tutup/g, '').trim();
            if (rest.length > 40) continue;
            if (t.length < bestLen) { best = el; bestLen = t.length; }
          }
          if (best && best.parentNode) best.parentNode.removeChild(best);
        } catch (e) {}
      }
      function removeSnapXPromo() {
        try {
          if ((location.hostname || '').indexOf('snapsave') < 0) return;
          // The green "Unduh Aplikasi Android SnapX" promo banner:
          // remove its smallest container, then also hide the little
          // chevron "v" collapse tab that sits on the banner's edge.
          // The tab is a separate, textless sibling element, which is
          // why the earlier banner removal left it behind.
          var cands = document.querySelectorAll('div, section, aside, header, footer');
          var best = null, bestLen = 1000000000, bestParent = null;
          for (var i = 0; i < cands.length; i++) {
            var el = cands[i];
            if (!el.isConnected) continue;
            var t = (el.innerText || '');
            if (t.indexOf('Unduh Aplikasi Android SnapX') === -1) continue;
            if (el.querySelector('form, input, textarea, video')) continue;
            if (t.length < bestLen) { best = el; bestLen = t.length; bestParent = el.parentElement; }
          }
          if (!best) return;
          if (bestParent) {
            var sibs = bestParent.children;
            var stash = [];
            for (var s = 0; s < sibs.length; s++) stash.push(sibs[s]);
            if (best.parentNode) best.parentNode.removeChild(best);
            for (var k = 0; k < stash.length; k++) {
              var sib = stash[k];
              if (!sib.isConnected || sib === best) continue;
              var st = (sib.innerText || '').trim();
              if (st !== '' && st !== 'v' && st !== 'V' && st !== '^') continue;
              if (sib.querySelector('form, input, textarea, video, a[href]')) continue;
              var r;
              try { r = sib.getBoundingClientRect(); } catch (e2) { continue; }
              if (r.width > 100 || r.height > 100) continue;
              sib.style.display = 'none';
            }
          } else if (best.parentNode) {
            best.parentNode.removeChild(best);
          }
        } catch (e) {}
      }
      function sweep() {
        try {
          if (!document.body) return;
          removeFakeContinue();
          removeSnapXPromo();
          var scripts = document.querySelectorAll('script[src]');
          for (var si = 0; si < scripts.length; si++) {
            var sc = scripts[si];
            var ssrc = sc.getAttribute('src') || '';
            if (AD_SRC.test(ssrc) && sc.parentNode) sc.parentNode.removeChild(sc);
          }
          var all = document.querySelectorAll('iframe, ins, [data-ad-client], [id], [class]');
          for (var i = 0; i < all.length; i++) {
            var el = all[i];
            if (!el.isConnected) continue;
            if (isDialogLike(el)) continue;
            if (isAdNode(el)) {
              var parent = el.parentElement;
              if (el.parentNode) el.parentNode.removeChild(el);
              if (parent) collapseEmptyParent(parent);
            }
          }
          if (/advertisement/i.test(document.body.textContent || '')) {
            var labels = document.querySelectorAll('div, span, p, section, aside');
            for (var j = 0; j < labels.length; j++) hideIfLabelOnly(labels[j]);
          }
          var fixed = document.querySelectorAll('div, section, aside');
          var removedOverlay = false;
          for (var k = 0; k < fixed.length; k++) {
            var f = fixed[k];
            if (!f.isConnected) continue;
            var cs;
            try { cs = window.getComputedStyle(f); } catch (e2) { continue; }
            if (cs.position !== 'fixed') continue;
            var r = f.getBoundingClientRect();
            if (r.width < window.innerWidth * 0.9 || r.height < window.innerHeight * 0.8) continue;
            if (!hasAdEvidence(f)) continue;
            if (isAppRoot(f)) continue;
            if (isDialogLike(f)) continue;
            if (f.parentNode) f.parentNode.removeChild(f);
            removedOverlay = true;
          }
          // Reset scroll locks only when this sweep actually removed
          // a fullscreen overlay — never indiscriminately (M9).
          if (removedOverlay) {
            try { document.body.style.overflow = ''; document.documentElement.style.overflow = ''; } catch (e3) {}
          }
        } catch (e) {}
      }
      var scheduled = false;
      function schedule() {
        if (scheduled) return; scheduled = true;
        setTimeout(function() { scheduled = false; sweep(); }, 120);
      }
      sweep();
      setInterval(sweep, 1000);
      if (window.MutationObserver && document.documentElement) {
        var mo = new MutationObserver(schedule);
        mo.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['src', 'id', 'class'] });
      }
      if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', sweep);
    })()
    """

    /// Reader-mode extraction (best effort): the <article> element, or
    /// the container with the most paragraph text. Scripts, chrome and
    /// inline event handlers are stripped; images are dropped.
    static let readabilityScript = """
    (function() {
      function clean(el) {
        var bad = el.querySelectorAll('script,style,nav,header,footer,aside,form,noscript,iframe,button,select,input');
        for (var i = 0; i < bad.length; i++) { bad[i].remove(); }
        var all = el.querySelectorAll('*');
        for (var j = 0; j < all.length; j++) {
          var attrs = all[j].attributes;
          for (var k = attrs.length - 1; k >= 0; k--) {
            if (attrs[k].name.slice(0, 2) === 'on') all[j].removeAttribute(attrs[k].name);
          }
        }
      }
      var title = document.title || '';
      var root = document.querySelector('article');
      if (!root) {
        var best = null, bestScore = 0;
        var cands = document.querySelectorAll('div,section,main');
        for (var i = 0; i < cands.length; i++) {
          var ps = cands[i].querySelectorAll('p');
          var len = 0;
          for (var j = 0; j < ps.length; j++) { len += (ps[j].innerText || '').trim().length; }
          if (ps.length >= 2 && len > bestScore) { bestScore = len; best = cands[i]; }
        }
        root = best || document.body;
      }
      var clone = root.cloneNode(true);
      clean(clone);
      var imgs = clone.querySelectorAll('img');
      for (var n = 0; n < imgs.length; n++) { imgs[n].remove(); }
      return JSON.stringify({title: title, html: (clone.innerHTML || '').slice(0, 200000)});
    })()
    """

    func applyMediaPlaybackSettings(_ settings: BrowserSettings) {
        MediaPlaybackAudio.apply(
            backgroundPlayback: settings.backgroundPlayback,
            pictureInPicture: settings.pictureInPicture)
    }

    func fetchArticle(completion: @escaping (String, String) -> Void) {
        evaluateJS(Self.readabilityScript) { result, _ in
            guard let str = result as? String, let data = str.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion("", "")
                return
            }
            completion(json["title"] as? String ?? "", json["html"] as? String ?? "")
        }
    }

    /// Quote a Swift string as a JavaScript string literal (JSON encoding).
    static func jsQuoted(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [s], options: []),
              let json = String(data: data, encoding: .utf8), json.count >= 2 else { return "\"\"" }
        return String(json.dropFirst().dropLast())
    }

    /// Collects the page's text nodes for on-device Apple translation:
    /// stores the nodes, installs `window.__mjrApplyTranslations(list)`,
    /// and returns the texts as a JSON array. Reloading the tab
    /// restores the original page. No server, no branding.
    static func appleTranslateCollectScript() -> String {
        """
        (function() {
          if (window.__mjrTranslateOn) return 'already';
          if (!document.body) return '[]';
          window.__mjrTranslateOn = true;
          var skip = {SCRIPT:1, STYLE:1, NOSCRIPT:1, TEXTAREA:1, OPTION:1, SELECT:1, INPUT:1, IFRAME:1};
          var nodes = [];
          var texts = [];
          var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          var n;
          while ((n = walker.nextNode())) {
            var p = n.parentElement;
            if (!p || skip[p.tagName]) continue;
            var t = n.nodeValue;
            if (!t || !t.trim()) continue;
            if (nodes.length >= 3000) break;
            nodes.push(n);
            texts.push(t);
          }
          window.__mjrTranslateNodes = nodes;
          window.__mjrApplyTranslations = function(list) {
            var done = 0;
            for (var i = 0; i < list.length && i < nodes.length; i++) {
              if (list[i]) { nodes[i].nodeValue = list[i]; done++; }
            }
            return done;
          };
          return JSON.stringify(texts);
        })()
        """
    }

    /// On-device page translation via Apple's Translation framework
    /// (iOS 26+). The source language is detected on device with
    /// NaturalLanguage because the direct TranslationSession
    /// initializer requires a known, already-installed source
    /// language; the session is reused while the (source, target)
    /// pair stays the same.
    @available(iOS 26.0, *)
    final class PageTranslator {
        enum Failure: Error { case sourceNotDetected }

        private var session: TranslationSession?
        private var sessionSource: Locale.Language?
        private var sessionTarget: Locale.Language?

        func translate(texts: [String], to target: Locale.Language) async throws -> [String] {
            guard let source = Self.detectSourceLanguage(from: texts) else {
                throw Failure.sourceNotDetected
            }
            if session == nil || sessionSource != source || sessionTarget != target {
                session = TranslationSession(installedSource: source, target: target)
                sessionSource = source
                sessionTarget = target
            }
            guard let session else { return texts }
            try await session.prepareTranslation()
            var out: [String] = []
            out.reserveCapacity(texts.count)
            for start in stride(from: 0, to: texts.count, by: 8) {
                let end = min(start + 8, texts.count)
                let batch = Array(texts[start..<end])
                let translated = try await withThrowingTaskGroup(of: (Int, String).self) { group in
                    for (i, t) in batch.enumerated() {
                        group.addTask { (i, try await session.translate(t).targetText) }
                    }
                    var ordered = Array(repeating: "", count: batch.count)
                    for try await (i, text) in group { ordered[i] = text }
                    return ordered
                }
                out.append(contentsOf: translated)
            }
            return out
        }

        private static func detectSourceLanguage(from texts: [String]) -> Locale.Language? {
            let sample = texts.prefix(24).joined(separator: " ")
            let trimmed = sample.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(String(trimmed.prefix(4000)))
            guard let language = recognizer.dominantLanguage else { return nil }
            return Locale.Language(identifier: language.rawValue)
        }
    }

    func findInPage(query: String, backwards: Bool, completion: ((Bool) -> Void)? = nil) {
        let q = Self.jsQuoted(query)
        evaluateJS("window.find(\(q), false, \(backwards ? "true" : "false"), true)") { result, _ in
            completion?(result as? Bool ?? false)
        }
    }

    func countFindMatches(query: String, completion: @escaping (Int) -> Void) {
        let q = Self.jsQuoted(query)
        let script = "(function(q){ if(!q) return 0; var t=(document.body?document.body.innerText:'')||''; var n=0,i=0; var l=q.toLowerCase(); var s=t.toLowerCase(); while((i=s.indexOf(l,i))!==-1){n++; i+=l.length;} return n; })(\(q))"
        evaluateJS(script) { result, _ in
            completion((result as? NSNumber)?.intValue ?? 0)
        }
    }

    func clearFindSelection() {
        evaluateJS("try { window.getSelection().removeAllRanges(); } catch (e) {}")
    }
}

// MARK: - Media audio session (background playback + PiP)
//
// WKWebView media only keeps playing after the app backgrounds when the
// app holds the audio background mode (INFOPLIST_KEY_UIBackgroundModes)
// AND the shared audio session is a playback session. WebKit respects
// the app's session; .mixWithOthers keeps other apps' audio playing too
// instead of hijacking it when the browser opens.

enum MediaPlaybackAudio {
    static func apply(backgroundPlayback: Bool, pictureInPicture: Bool) {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            if backgroundPlayback || pictureInPicture {
                try audioSession.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try audioSession.setActive(true)
            } else {
                try audioSession.setActive(false, options: [.notifyOthersOnDeactivation])
            }
        } catch {
            // Best-effort: foreground playback still works without it.
        }
    }
}

// MARK: - WKWebView wrapper

struct BrowserWebView: UIViewRepresentable {
    @ObservedObject var session: BrowserSession
    var tabID: UUID
    var settings: BrowserSettings
    var interfaceStyle: UIUserInterfaceStyle = .unspecified

    func makeCoordinator() -> Coordinator { Coordinator(session: session, tabID: tabID) }

    func makeUIView(context: Context) -> WKWebView {
        if let existing = session.webViews[tabID] {
            // A new coordinator was created for this tab (e.g. after a tab
            // switch, since only the selected tab's view is in the
            // hierarchy): re-attach the state observations, or progress /
            // loading / title / URL stop updating and the stop button
            // freezes on the X icon.
            existing.overrideUserInterfaceStyle = interfaceStyle
            context.coordinator.observe(webView: existing)
            return existing
        }
        let isIncognito = session.tabs.first(where: { $0.id == tabID })?.isIncognito ?? false
        let config = WKWebViewConfiguration()
        // Imported WebExtension resources (mjrext://<extId>/<path>).
        // Registered once per configuration, before the web view exists.
        config.setURLSchemeHandler(MJRExtensionResourceHandler.shared, forURLScheme: "mjrext")
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = settings.pictureInPicture
        if isIncognito {
            // Private tabs: nothing is persisted — separate process pool and
            // a non-persistent data store (no cookies, cache or history kept).
            config.websiteDataStore = WKWebsiteDataStore.nonPersistent()
            config.processPool = WKProcessPool()
        }
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.overrideUserInterfaceStyle = interfaceStyle
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = settings.gestureEdgeSwipe
        // Pull down from the top to reload, Safari-style (toggleable).
        if settings.gesturePullRefresh {
            let refreshControl = UIRefreshControl()
            refreshControl.addTarget(context.coordinator, action: #selector(Coordinator.didPullToRefresh(_:)), for: .valueChanged)
            webView.scrollView.refreshControl = refreshControl
        }
        // DevTools bridge: message handler + document-start script, added
        // before the first load so early console/network activity is seen.
        config.userContentController.add(context.coordinator, name: "mjrDevTools")
        // Blob media chunks for the automatic media detector.
        config.userContentController.add(context.coordinator, name: "mjrMediaBlob")
        config.userContentController.add(context.coordinator, name: "mjrDashManifest")
        // Live media reports from the page's own fetch/XHR hooks.
        config.userContentController.add(context.coordinator, name: "mjrLiveMedia")
        // Login capture: handler + document-end script, added before the
        // first load so login forms are seen (configureContent re-adds
        // the script after every navigation).
        config.userContentController.add(context.coordinator, name: "mjrLogin")
        // Lift geometry: the lift script reports the highest lifted
        // bar edge so the floating buttons hug the web navbar.
        config.userContentController.add(context.coordinator, name: "mjrLiftGeometry")
        // Block stats: failed tracker/ad loads reported by the page.
        config.userContentController.add(context.coordinator, name: "mjrBlockStats")
        // Terabox share: the in-page share button posts the share URL so
        // the native Terabox downloader opens prefilled.
        config.userContentController.add(context.coordinator, name: "mjrTeraboxShare")
        config.userContentController.addUserScript(WKUserScript(
            source: PasswordStore.detectionScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true))
        config.userContentController.addUserScript(WKUserScript(
            source: BrowserSession.bottomBarLiftScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true))
        config.userContentController.addUserScript(WKUserScript(
            source: DevToolsBridge.script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true))
        config.userContentController.addUserScript(WKUserScript(
            source: BlockStats.script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true))
        // Background playback: keep the page "visible" so players do not
        // pause themselves when the app backgrounds.
        if settings.backgroundPlayback {
            config.userContentController.addUserScript(WKUserScript(
                source: BrowserSession.backgroundPlaybackScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true))
        }
        webView.allowsLinkPreview = settings.linkPreview
        if #available(iOS 16.4, *) { webView.isInspectable = settings.webInspector }
        session.webViews[tabID] = webView
        // Apply rules/scripts once created (compile is async; reload after apply).
        session.applyRulesAndScripts(settings: settings)
        if let pending = session.tabs.first(where: { $0.id == tabID })?.pendingURL {
            session.loadingPending[tabID] = pending
            webView.load(URLRequest(url: pending))
        }
        context.coordinator.observe(webView: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        session.applyScrollInsets()
        // Theme changes reach the page through the web view's own
        // interface style (see BrowserView's theme onChange, which
        // also reloads so the page re-evaluates its color scheme).
        if webView.overrideUserInterfaceStyle != interfaceStyle {
            webView.overrideUserInterfaceStyle = interfaceStyle
        }
        // Gesture toggles apply live (Reynard-style individual toggles).
        webView.allowsBackForwardNavigationGestures = settings.gestureEdgeSwipe
        if settings.gesturePullRefresh {
            if webView.scrollView.refreshControl == nil {
                let refreshControl = UIRefreshControl()
                refreshControl.addTarget(context.coordinator, action: #selector(Coordinator.didPullToRefresh(_:)), for: .valueChanged)
                webView.scrollView.refreshControl = refreshControl
            }
        } else {
            webView.scrollView.refreshControl = nil
        }
        guard let tab = session.tabs.first(where: { $0.id == tabID }),
              let pending = tab.pendingURL else { return }
        // Issue each pending URL exactly once. Comparing webView.url
        // against pending is unreliable (servers redirect, WebKit
        // normalises bare domains with a trailing slash), and re-issuing
        // load() on every state tick restarts the load forever.
        if session.loadingPending[tabID] != pending {
            session.loadingPending[tabID] = pending
            webView.load(URLRequest(url: pending))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, UIScrollViewDelegate {
        let session: BrowserSession
        let tabID: UUID
        private var observations: [NSKeyValueObservation] = []
        private weak var webView: WKWebView?
        private var lastScrollY: CGFloat = 0
        init(session: BrowserSession, tabID: UUID) { self.session = session; self.tabID = tabID }

        @objc func didPullToRefresh(_ sender: UIRefreshControl) {
            webView?.reload()
        }

        // Safari-style collapsing chrome (v1.1.6): scrolling down hides
        // the full bottom bar into a host-only mini pill; scrolling up
        // (or reaching the top) brings it back. Hysteresis (12pt) keeps
        // it from flapping on small jitters, and the 80pt floor keeps
        // short pages and the top of the page expanded. Runs on the
        // main thread (UIKit delegate), so the @Published flip is safe.
        // Only the selected tab drives it; a background tab never
        // scrolls under the user's finger, and the start page has no
        // page scroll at all, so both force the bar back open.
        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard session.selectedID == tabID else { return }
            let y = scrollView.contentOffset.y
            if session.tabs.first(where: { $0.id == tabID })?.showsStartPage == true {
                if session.chromeCollapsed { session.chromeCollapsed = false }
                lastScrollY = y
                return
            }
            if y <= 0 {
                if session.chromeCollapsed { session.chromeCollapsed = false }
            } else if !session.suppressChromeCollapse {
                if y > lastScrollY + 12 && y > 80 {
                    if !session.chromeCollapsed { session.chromeCollapsed = true }
                } else if y < lastScrollY - 12 {
                    if session.chromeCollapsed { session.chromeCollapsed = false }
                }
            }
            lastScrollY = y
        }

        func observe(webView: WKWebView) {
            self.webView = webView
            // Safari-style collapsing chrome: this coordinator watches
            // the page scroll (UIScrollViewDelegate, assigned here so
            // re-attached tabs get it too).
            webView.scrollView.delegate = self
            session.applyScrollInsets()
            session.installBottomBarLift(to: webView)
            // Correct any stale tab state left by a previous coordinator
            // (e.g. isLoading stuck true) right away.
            session.updateTab(id: tabID, title: webView.title, urlString: webView.url?.absoluteString,
                              progress: webView.estimatedProgress, isLoading: webView.isLoading,
                              canGoBack: webView.canGoBack, canGoForward: webView.canGoForward)
            observations = [
                webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                    guard let self else { return }
                    self.session.updateTab(id: self.tabID, progress: wv.estimatedProgress)
                },
                webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
                    guard let self else { return }
                    self.session.updateTab(id: self.tabID, title: wv.title)
                },
                webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                    guard let self, let url = wv.url else { return }
                    self.session.updateTab(id: self.tabID, urlString: url.absoluteString,
                                           canGoBack: wv.canGoBack, canGoForward: wv.canGoForward)
                    let urlString = url.absoluteString
                    if urlString.hasPrefix("http://") || urlString.hasPrefix("https://") {
                        self.session.recordHistoryIfNeeded(tabID: self.tabID, title: wv.title ?? "", urlString: urlString)
                    }
                },
                webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
                    guard let self else { return }
                    if !wv.isLoading { wv.scrollView.refreshControl?.endRefreshing() }
                    self.session.updateTab(id: self.tabID, isLoading: wv.isLoading,
                                           canGoBack: wv.canGoBack, canGoForward: wv.canGoForward)
                },
            ]
        }

        // A requested navigation has started or ended: the pending URL is
        // in WebKit's hands now and must not be re-issued.
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            session.clearPending(for: tabID)
            // The page committed: any earlier load failure of this
            // tab no longer describes what is on screen. The HTTP
            // error state is deliberately NOT cleared here: it is
            // set by the response callback of this same navigation,
            // which runs before didCommit.
            session.clearLoadError(for: tabID)
            // A new document: the fill suggestion belongs to the old
            // page. Drop it, and re-arm offers for the new page.
            // (The save prompt is deliberately left alone: it is raised
            // by the submitted login form and must survive the login
            // navigation to be shown.)
            session.autofillOffer = nil
            session.autofillSilenced = false
            session.refreshCompatibility(for: webView)
            installDocumentStartExtensions(into: webView)
            // Fresh document: drop the previous page's bar geometry
            // and plant the lift script + current chrome height now,
            // so the first paint already lifts from the measured
            // value instead of the script default.
            session.clearLiftGeometry(for: tabID)
            session.installBottomBarLift(to: webView)
            session.pushDevToolsCollect(to: webView)
            session.installPinchZoom(to: webView)
        }

        /// Evaluates document-start extensions directly in the new
        /// document. User scripts registered during didCommit do not
        /// reliably run in the committing document, so without this
        /// a document-start script (Gallery Unlock) never ran at all
        /// on single-page apps — no badge, camera straight away. The
        /// guarded source makes a second run (user script, or the
        /// didFinish call below) a no-op. Runs before any page script
        /// can open the picker, which is all the hijack needs.
        private func installDocumentStartExtensions(into webView: WKWebView) {
            let settings = session.latestSettings
            for ext in settings.extensions where ext.enabled && ext.atDocumentStart && ext.runs(on: webView.url) {
                webView.evaluateJavaScript(ext.guardedSource, completionHandler: nil)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            session.clearPending(for: tabID)
            session.clearLoadError(for: tabID)
            session.refreshCompatibility(for: webView)
            installDocumentStartExtensions(into: webView)
            session.applyZoom(to: webView)
            session.reapplyForensicsFlag(to: webView)
            session.installBottomBarLift(to: webView)
            session.pushDevToolsCollect(to: webView)
            session.scheduleMediaScan()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            session.clearPending(for: tabID)
            session.recordLoadError(for: tabID, error: error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            session.clearPending(for: tabID)
            session.recordLoadError(for: tabID, error: error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            // The page's process was reclaimed (jetsam on a heavy
            // page): the view goes blank and stays blank until a new
            // navigation, which previously left killing the app or
            // closing the tab as the only way back. Re-issue the
            // tab's URL in place when it is the visible tab, so the
            // page comes back with a plain reload afterwards.
            guard session.selectedID == tabID else { return }
            session.clearLoadError(for: tabID)
            if webView.url != nil {
                webView.reload()
            } else if let tab = session.tabs.first(where: { $0.id == tabID }),
                      !tab.urlString.isEmpty,
                      let url = URL(string: tab.urlString) {
                webView.load(URLRequest(url: url))
            }
        }

        // File URLs (same extension set as download capture below), used
        // by the no-redirect rules so real downloads are never dropped.
        private static let downloadExtensions: Set<String> = ["zip", "rar", "7z", "apk", "ipa", "dmg", "exe", "msi", "pkg", "iso", "torrent", "mp4", "mkv", "mov", "mp3", "flac", "epub"]

        private static func isFileURL(_ url: URL) -> Bool {
            downloadExtensions.contains(url.pathExtension.lowercased())
        }

        /// Local/LAN hosts are exempt from HTTPS-Only upgrades.
        private static func isLocalHost(_ url: URL) -> Bool {
            guard let host = url.host?.lowercased() else { return false }
            if host == "localhost" || host.hasSuffix(".local") { return true }
            if host.hasPrefix("127.") || host.hasPrefix("10.") || host.hasPrefix("192.168.") { return true }
            if host.hasPrefix("172.") {
                let second = host.split(separator: ".").dropFirst().first.flatMap { Int($0) } ?? -1
                if (16...31).contains(second) { return true }
            }
            return false
        }

        // Download capture: attachment responses and non-web files go to the MJR Browser queue.
        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            let downloadExts = ["zip", "rar", "7z", "apk", "ipa", "dmg", "exe", "msi", "pkg", "iso", "torrent", "mp4", "mkv", "mov", "mp3", "flac", "epub"]
            var isDownload = false
            var suggestedName: String?
            if let http = navigationResponse.response as? HTTPURLResponse,
               let disp = http.value(forHTTPHeaderField: "Content-Disposition") {
                if disp.lowercased().contains("attachment") { isDownload = true }
                // The final response of a redirect chain (e.g. a GitHub
                // Actions artifact download) carries the real filename
                // here, while the URL itself is an opaque storage id.
                // Pass it through so the queue shows the real name.
                if let name = DownloadEngine.fileNameFromContentDisposition(disp) {
                    let cleaned = DownloadStore.cleanFileName(name)
                    if cleaned != "download" { suggestedName = cleaned }
                }
            }
            let mime = navigationResponse.response.mimeType ?? ""
            if let url = navigationResponse.response.url {
                let http = navigationResponse.response as? HTTPURLResponse
                var headers: [String: String] = [:]
                if let fields = http?.allHeaderFields {
                    for (k, v) in fields { headers[String(describing: k)] = String(describing: v) }
                }
                session.recordNavigation(tabID: tabID, url: url, status: http?.statusCode ?? 0, responseHeaders: headers)
            }
            if let url = navigationResponse.response.url {
                let ext = url.pathExtension.lowercased()
                if downloadExts.contains(ext) && !mime.hasPrefix("text/html") { isDownload = true }
            }
            // Servers that hide the filename (e.g. /download?id=123) but serve
            // a binary payload: treat octet-stream and archive/executable
            // payloads as downloads too, so they land in the MJR Browser queue
            // automatically instead of opening a blank page.
            let downloadMimes = ["application/octet-stream", "application/zip",
                "application/x-rar-compressed", "application/x-7z-compressed",
                "application/x-msdownload", "application/x-apple-diskimage",
                "application/x-iso9660-image", "application/x-bittorrent",
                "application/x-executable"]
            if downloadMimes.contains(mime) { isDownload = true }
            // HTTP error pages: the final response of the main frame
            // carries the status (redirects are followed internally
            // by WebKit, so a 3xx never lands here as a page). Only
            // the main frame counts — a 404 image or iframe must not
            // brand the whole page as broken. Downloads keep their
            // own queue error path and are exempt.
            if !isDownload, navigationResponse.isForMainFrame,
               let http = navigationResponse.response as? HTTPURLResponse {
                let status = http.statusCode
                if status >= 400 {
                    session.setHTTPError(for: tabID, status: status)
                } else if status >= 100 {
                    session.clearHTTPError(for: tabID)
                }
            }
            if isDownload, let url = navigationResponse.response.url {
                session.onDownloadCaptured?(url, suggestedName)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // Ad-host navigation block: SnapSave-style pages arm a global
            // click listener (or a disguised link) that opens an ad host
            // in a new window / takes over the tab. WebKit reports those
            // as linkActivated, so the popup blocker alone never sees
            // them. Any navigation whose destination host is a known ad
            // host is cancelled here, in every frame and for every
            // navigation type, while AdBlock is on.
            if session.latestSettings.adBlockEnabled,
               let destHost = navigationAction.request.url?.host,
               AdBlockRules.isAdHost(destHost) {
                decisionHandler(.cancel)
                return
            }
            // HTTPS-Only mode (Firefox): upgrade http:// main-frame
            // navigations to https://; local/LAN hosts are exempt.
            if session.latestSettings.httpsOnly,
               let url = navigationAction.request.url,
               url.scheme == "http",
               navigationAction.targetFrame?.isMainFrame == true,
               !Self.isLocalHost(url) {
                var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                comps?.scheme = "https"
                if let https = comps?.url {
                    decisionHandler(.cancel)
                    webView.load(URLRequest(url: https))
                    return
                }
            }
            // No-redirect mode: script-opened windows (window.open,
            // popups) to another host are dropped outright instead of
            // taking over this tab; file URLs still load so download
            // capture catches them. Tapped links (linkActivated, e.g.
            // long-press "Open in new tab") keep the existing same-tab
            // behaviour.
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                if session.latestSettings.noRedirects,
                   navigationAction.navigationType != .linkActivated,
                   url.host != webView.url?.host,
                   !Self.isFileURL(url) {
                    decisionHandler(.cancel)
                    return
                }
                webView.load(URLRequest(url: url))
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            // Ad-host windows are dropped before any other popup logic:
            // a click-driven window.open() to an ad host reports as
            // linkActivated and would otherwise load in this tab.
            if session.latestSettings.adBlockEnabled,
               let destHost = navigationAction.request.url?.host,
               AdBlockRules.isAdHost(destHost) {
                return nil
            }
            // No-redirect mode drops cross-host script-opened windows
            // outright (the in-page script covers tapped links).
            if session.latestSettings.noRedirects,
               navigationAction.navigationType != .linkActivated,
               let url = navigationAction.request.url,
               url.host != webView.url?.host,
               !Self.isFileURL(url) {
                return nil
            }
            // Popup blocker: script-opened windows (window.open) are
            // dropped when enabled; links the user tapped (linkActivated)
            // still open in this tab.
            if navigationAction.navigationType != .linkActivated, session.latestSettings.blockPopups {
                return nil
            }
            if let url = navigationAction.request.url { webView.load(URLRequest(url: url)) }
            return nil
        }

        // JavaScript dialogs: without these WKUIDelegate methods
        // WebKit silently drops alert()/confirm()/prompt() — confirm()
        // returns false and prompt() returns null with no dialog ever
        // shown. That made confirm-gated page buttons (Delete Draft,
        // the photo remove button on the inspection app) look dead:
        // the tap ran, the page asked "are you sure?", got an instant
        // "no", and did nothing. Browsers show native dialogs, so
        // this app does the same, and always calls the completion
        // handler exactly once.
        //
        // Dialog queue (audit v1.2.46 browser M4): a second dialog
        // arriving while one is on screen used to present on top of
        // the presented controller and silently fail, leaving its
        // completion handler uncalled and the page hung. Dialogs
        // from one tab now run strictly FIFO through this queue, and
        // a dialog whose tab is not selected when its turn comes is
        // answered with the safe default instead of appearing over
        // the foreground tab.
        private var jsDialogQueue: [() -> Void] = []
        private var jsDialogActive = false

        private func enqueueJSDialog(_ present: @escaping () -> Void) {
            jsDialogQueue.append(present)
            drainJSDialogQueue()
        }

        private func drainJSDialogQueue() {
            guard !jsDialogActive, !jsDialogQueue.isEmpty else { return }
            jsDialogActive = true
            jsDialogQueue.removeFirst()()
        }

        private func jsDialogFinished() {
            jsDialogActive = false
            drainJSDialogQueue()
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            presentJSDialog(on: webView, title: nil, message: message, actions: [
                ("OK", .default, { completionHandler() })
            ], onNoPresenter: completionHandler)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            presentJSDialog(on: webView, title: nil, message: message, actions: [
                ("Batal", .cancel, { completionHandler(false) }),
                ("OK", .default, { completionHandler(true) })
            ], onNoPresenter: { completionHandler(false) })
        }

        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
            enqueueJSDialog { [weak self] in
                guard let self else { completionHandler(nil); return }
                guard tabID == session.selectedID else {
                    jsDialogFinished()
                    completionHandler(nil)
                    return
                }
                guard let presenter = topViewController(for: webView) else {
                    jsDialogFinished()
                    completionHandler(nil)
                    return
                }
                let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
                alert.addTextField { $0.text = defaultText }
                alert.addAction(UIAlertAction(title: "Batal", style: .cancel) { _ in
                    self.jsDialogFinished()
                    completionHandler(nil)
                })
                alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                    self.jsDialogFinished()
                    completionHandler(alert.textFields?.first?.text)
                })
                presenter.present(alert, animated: true) {
                    // Presentasi gagal (presenter hilang): jangan
                    // gantung halaman — jawab default.
                    if alert.presentingViewController == nil {
                        self.jsDialogFinished()
                        completionHandler(nil)
                    }
                }
            }
        }

        private func presentJSDialog(on webView: WKWebView, title: String?, message: String, actions: [(String, UIAlertAction.Style, () -> Void)], onNoPresenter: @escaping () -> Void) {
            enqueueJSDialog { [weak self] in
                guard let self else { onNoPresenter(); return }
                guard tabID == session.selectedID else {
                    jsDialogFinished()
                    onNoPresenter()
                    return
                }
                guard let presenter = topViewController(for: webView) else {
                    jsDialogFinished()
                    onNoPresenter()
                    return
                }
                let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
                for (title, style, handler) in actions {
                    alert.addAction(UIAlertAction(title: title, style: style) { _ in
                        self.jsDialogFinished()
                        handler()
                    })
                }
                presenter.present(alert, animated: true) {
                    if alert.presentingViewController == nil {
                        self.jsDialogFinished()
                        onNoPresenter()
                    }
                }
            }
        }

        private func topViewController(for webView: WKWebView) -> UIViewController? {
            var root = webView.window?.rootViewController
            if root == nil {
                root = UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .flatMap { $0.windows }
                    .first { $0.isKeyWindow }?.rootViewController
            }
            var top = root
            while let presented = top?.presentedViewController { top = presented }
            return top
        }

        // Media capture (getUserMedia): without this delegate method
        // WebKit denies every camera/microphone request from a page.
        // Per-origin prompt (audit v1.2.46 browser M5): izin sistem
        // saja tidak cukup — SETIAP origin harus disetujui pengguna,
        // kecuali grant "selalu izinkan" yang sudah diingat untuk
        // origin itu. Penolakan tidak diingat. Tab samaran selalu
        // bertanya dan tidak pernah mengingat.
        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            guard type == .camera || type == .microphone || type == .cameraAndMicrophone else {
                decisionHandler(.deny)
                return
            }
            let host = origin.host
            let needsCamera = (type == .camera || type == .cameraAndMicrophone)
            let needsMic = (type == .microphone || type == .cameraAndMicrophone)
            let isIncognito = session.tabs.first(where: { $0.id == tabID })?.isIncognito == true
            let decide: (Bool) -> Void = { granted in
                DispatchQueue.main.async { decisionHandler(granted ? .grant : .deny) }
            }
            // Langkah 1 — otorisasi sistem: penolakan di level sistem
            // menolak permintaan apa pun, tanpa prompt origin.
            let cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
            let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            if (needsCamera && (cameraStatus == .denied || cameraStatus == .restricted))
                || (needsMic && (micStatus == .denied || micStatus == .restricted)) {
                decide(false)
                return
            }
            let proceedAfterSystem: () -> Void = { [weak self] in
                guard let self else { decide(false); return }
                let camOK = !needsCamera || AVCaptureDevice.authorizationStatus(for: .video) == .authorized
                let micOK = !needsMic || AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                guard camOK && micOK else { decide(false); return }
                // Langkah 2 — grant yang diingat untuk origin ini.
                if !isIncognito, session.mediaPermissionGranted?(host, needsCamera, needsMic) == true {
                    decide(true)
                    return
                }
                // Langkah 3 — prompt per origin. Hanya tab terpilih
                // yang boleh bertanya; tab latar ditolak diam-diam,
                // dan satu prompt yang sedang menunggu menolak
                // pendatang baru supaya decisionHandler pendahulu
                // tidak pernah menggantung.
                guard tabID == session.selectedID, session.pendingMediaPermission == nil else {
                    decide(false)
                    return
                }
                let request = MediaPermissionRequest(host: host, needsCamera: needsCamera, needsMic: needsMic, isIncognito: isIncognito) { [weak self] granted, remember in
                    guard let self else { decide(false); return }
                    if granted, remember {
                        session.onMediaPermissionRemember?(host, needsCamera, needsMic)
                    }
                    // Hanya satu permintaan yang bisa tertunda (guard
                    // di atas), jadi yang tertunda pasti permintaan
                    // ini — tidak perlu membandingkan id.
                    session.pendingMediaPermission = nil
                    decide(granted)
                }
                Task { @MainActor in self.session.pendingMediaPermission = request }
            }
            if (!needsCamera || cameraStatus == .authorized) && (!needsMic || micStatus == .authorized) {
                proceedAfterSystem()
                return
            }
            // Ada yang masih belum diputuskan: tanya sistem sekali
            // per jenis perangkat, lalu lanjut ke langkah 2/3.
            let group = DispatchGroup()
            if needsCamera && cameraStatus == .notDetermined {
                group.enter()
                AVCaptureDevice.requestAccess(for: .video) { _ in group.leave() }
            }
            if needsMic && micStatus == .notDetermined {
                group.enter()
                AVCaptureDevice.requestAccess(for: .audio) { _ in group.leave() }
            }
            group.notify(queue: .main, execute: proceedAfterSystem)
        }

        // Link long-press menu (Safari/Chrome parity): open, open in a
        // new (or private) tab, download the linked file, copy/share the
        // link, bookmark, reading list. Returning nil for non-link
        // elements keeps WebKit's built-in menu (images, etc.).
        func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                     completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
            guard let linkURL = elementInfo.linkURL else { completionHandler(nil); return }
            let configuration = UIContextMenuConfiguration(identifier: linkURL as NSURL, previewProvider: nil) { [weak self] _ in
                guard let self else { return UIMenu(children: []) }
                let open = UIAction(title: "Buka", image: UIImage(systemName: "arrow.up.forward.square")) { _ in
                    self.session.select(self.tabID)
                    self.session.navigateSelected(to: linkURL)
                }
                let newTab = UIAction(title: "Buka di Tab Baru", image: UIImage(systemName: "plus.square.on.square")) { _ in
                    self.session.newTab(url: linkURL)
                }
                let privateTab = UIAction(title: "Buka di Tab Pribadi Baru", image: UIImage(systemName: "eye.slash")) { _ in
                    self.session.newTab(url: linkURL, isIncognito: true)
                }
                let download = UIAction(title: "Unduh File Tertaut", image: UIImage(systemName: "arrow.down.circle")) { _ in
                    self.session.onDownloadCaptured?(linkURL, nil)
                }
                let copy = UIAction(title: "Salin Link", image: UIImage(systemName: "link")) { _ in
                    UIPasteboard.general.url = linkURL
                }
                let share = UIAction(title: "Bagikan…", image: UIImage(systemName: "square.and.arrow.up")) { _ in
                    Self.presentShareSheet(url: linkURL, sourceView: webView)
                }
                let bookmark = UIAction(title: "Tambah ke Bookmark", image: UIImage(systemName: "bookmark")) { _ in
                    self.session.onBookmarkAdd?(linkURL.absoluteString, webView.title ?? "")
                }
                let reading = UIAction(title: "Tambah ke Daftar Bacaan", image: UIImage(systemName: "eyeglasses")) { _ in
                    self.session.onReadingListAdd?(linkURL.absoluteString, webView.title ?? "")
                }
                return UIMenu(title: linkURL.absoluteString, children: [open, newTab, privateTab, download, copy, share, bookmark, reading])
            }
            completionHandler(configuration)
        }

        /// Shares a URL from UIKit land (the context menu has no SwiftUI
        /// ShareLink): presents on the key window's root view controller.
        private static func presentShareSheet(url: URL, sourceView: UIView) {
            let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = sourceView
                popover.sourceRect = CGRect(x: sourceView.bounds.midX, y: sourceView.bounds.midY, width: 1, height: 1)
            }
            let keyWindow = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow }
            keyWindow?.rootViewController?.present(sheet, animated: true)
        }

        // Login-form bridge messages (save prompts, autofill offers).
        // Private tabs never save or fill logins.
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "mjrMediaBlob" {
                guard let body = message.body as? [String: Any] else { return }
                session.onBlobMessage(body)
                return
            }
            if message.name == "mjrDashManifest" {
                guard let body = message.body as? [String: Any] else { return }
                session.onDashManifestMessage(body)
                return
            }
            if message.name == "mjrBlockStats" {
                guard let body = message.body as? [String: Any] else { return }
                session.onBlockStatsMessage?(tabID, body)
                return
            }
            if message.name == "mjrLogin" {
                guard let body = message.body as? [String: Any] else { return }
                if session.tabs.first(where: { $0.id == tabID })?.isIncognito == true { return }
                // Hanya dari frame utama: pesan dari iframe tidak
                // boleh memicu prompt simpan login (audit M3).
                guard message.frameInfo.isMainFrame else { return }
                session.onLoginMessage?(tabID, body)
                return
            }
            if message.name == "mjrLiftGeometry" {
                guard let body = message.body as? [String: Any] else { return }
                Task { @MainActor in session.onLiftGeometryMessage(tabID: tabID, body: body) }
                return
            }
            if message.name == "mjrLiveMedia" {
                guard let body = message.body as? [String: Any] else { return }
                session.onLiveMediaMessage(tabID: tabID, body: body)
                return
            }
            if message.name == "mjrTeraboxShare" {
                guard let body = message.body as? [String: Any],
                      let url = body["url"] as? String, !url.isEmpty else { return }
                Task { @MainActor in session.onTeraboxShare?(url) }
                return
            }
            guard message.name == "mjrDevTools",
                  let body = message.body as? [String: Any] else { return }
            session.onDevToolsMessage?(tabID, body)
        }
    }
}

// MARK: - Favicon (Google's favicon service, globe fallback)

struct FaviconView: View {
    var host: String
    var size: CGFloat = 28
    /// Tab samaran: JANGAN pernah meminta favicon ke Google — host
    /// yang dikunjungi secara privat tidak boleh bocor ke pihak
    /// ketiga (audit v1.2.46 M7). Begitu juga host lokal/LAN.
    var isPrivate: Bool = false

    /// Host lokal atau alamat IP privat: favicon-nya tidak ada di
    /// layanan Google, dan mengirim host LAN ke Google adalah
    /// kebocoran informasi jaringan lokal.
    private var isLocalHost: Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h.isEmpty || h == "localhost" || h == "::1" || h.hasSuffix(".local") { return true }
        if h.contains(":") { return true } // literal IPv6
        if !h.contains(".") { return true } // nama host label tunggal (LAN)
        let parts = h.split(separator: ".")
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        if octets[0] == 10 || octets[0] == 127 { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        if octets[0] == 169 && octets[1] == 254 { return true }
        return false
    }

    var body: some View {
        if host.isEmpty || isPrivate || isLocalHost {
            Image(systemName: "globe")
                .font(.system(size: size * 0.6))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
        } else {
            AsyncImage(url: URL(string: "https://www.google.com/s2/favicons?domain=\(host)&sz=64")) { image in
                image.resizable().scaledToFit()
            } placeholder: {
                Image(systemName: "globe")
                    .font(.system(size: size * 0.6))
                    .foregroundStyle(.secondary)
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
        }
    }
}

// MARK: - Shared address-input resolution (URL vs. search query)

func resolveAddressInput(_ raw: String, engine: String) -> URL? {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    let lower = text.lowercased()
    let looksLikeHost = text.contains(".") || lower.hasPrefix("localhost")
    if text.contains(" ") || (!looksLikeHost && URL(string: text)?.scheme == nil) {
        return SearchEngine.searchURL(for: engine, query: text)
    }
    if text.hasPrefix("http://") || text.hasPrefix("https://") {
        return URL(string: text)
    }
    // Bare IP literals (10.128.4.218:5000), localhost and .local hosts are
    // plain-HTTP LAN servers — forcing https:// breaks them outright, so
    // they get http://. Everything else keeps the https:// default.
    let hostPart = lower.split(separator: "/", maxSplits: 1).first ?? Substring(lower)
    let host = hostPart.split(separator: ":").first.map(String.init) ?? ""
    let octets = host.split(separator: ".")
    let isIPLiteral = octets.count == 4 && octets.allSatisfy { Int($0) != nil }
    let isLocal = isIPLiteral || host == "localhost" || host.hasSuffix(".local")
    return URL(string: (isLocal ? "http://" : "https://") + text)
}

// MARK: - Browser UI (Safari-style floating navbar + Chrome-style overview)

/// Reports the navbar's height so the scroll inset and the
/// bottom-bar lift can hug the real pill instead of a magic number.
private struct ChromeStackHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Frames in the browser coordinate space, for the real overlap between
/// the web viewport and the floating navbar (see refreshChromeOverlap).
private struct WebViewFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}
private struct NavBarFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

/// Pembaca bingkai navbar langsung, tanpa PreferenceKey: di perangkat,
/// nilai NavBarFrameKey tidak pernah sampai ke handler (semua log probe
/// selalu pillTop=0, di semua build termasuk yang sudah punya force-push
/// saat pil menciut), sehingga jalur ukur itu mati dan geometri pil
/// tidak pernah ditanam ke halaman. Callback onAppear + onChange(of:
/// frame) meliput mount, rotasi, dan animasi menciut/mengembang pil;
/// laporannya di-dispatch async supaya tidak mengubah state saat
/// layout berjalan.
private struct NavBarFrameReader: View {
    var onFrame: (CGRect) -> Void
    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { report(proxy.frame(in: .global)) }
                .onChange(of: proxy.frame(in: .global)) { report($0) }
        }
    }
    private func report(_ frame: CGRect) {
        DispatchQueue.main.async { onFrame(frame) }
    }
}

struct BrowserView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    @Environment(\.scenePhase) var scenePhase
    /// When the browser lives in the bottom tab bar, "Kembali ke
    /// Download" switches to the Downloads tab instead of dismissing.
    var onExitToDownloads: (() -> Void)? = nil
    @StateObject private var session = BrowserSession()
    @State private var addressDraft = ""
    @State private var isEditingAddress = false
    @State private var chromeStackHeight: CGFloat = 0
    @State private var collapsedChromeHeight: CGFloat = 0
    @State private var bottomSafeInset: CGFloat = 0
    @State private var webViewFrame: CGRect = .zero
    @State private var navBarFrame: CGRect = .zero
    @Namespace private var pillMorphNamespace
    @State private var showingAdBlock = false
    @State private var showingSiteInfo = false
    @State private var showingCookies = false
    @State private var showingSiteConfig = false
    @State private var showingMedia = false
    @State private var showingSourceDownload = false
    @State private var showingForensics = false
    @State private var showingCaptureAll = false
    @State private var showingViewSource = false
    @State private var sessionExportURL: URL?
    @State private var showingSessionExport = false
    @State private var pageCaptureURL: URL?
    @State private var showingPageCapture = false
    @State private var showingTerabox = false
    @State private var teraboxPrefillURL = ""
    @State private var showingOverview = false
    @State private var showingAI = false
    @State private var showingDevTools = false
    @State private var showingHistory = false
    @State private var showingBookmarks = false
    @State private var showingBackHistory = false
    @State private var showingForwardHistory = false
    @State private var showingClearData = false
    @State private var showingReader = false
    @State private var readerTitle = ""
    @State private var readerHTML = ""
    @State private var showingTranslate = false
    @State private var translatedTab: UUID?
    @State private var showingFind = false
    @State private var findQuery = ""
    @State private var findCount = 0
    @State private var showingReadingList = false
    @State private var showingMenuSheet = false
    @State private var showingSettingsSheet = false

    // MARK: - Via-style bottom-sheet menu (icon grid, 3 kolom, scroll ke bawah)

    private struct MenuGridItem: Identifiable {
        let id = UUID()
        let label: String
        let systemImage: String
        var isEnabled: Bool = true
        var isDestructive: Bool = false
        var isActive: Bool = false
        /// Runs without dismissing the sheet (used by the "Alat" page-switch cell).
        var keepsSheetOpen: Bool = false
        let action: () -> Void
    }

    // MARK: macOS browser (v1.1.20 Floating Chrome, K)
    //
    // On Mac (Catalyst) the browser is full-bleed: the page fills
    // the window and the chrome floats over it — a pill toolbar at
    // the top center, and the sidebar as a slide-in overlay summoned
    // by the pill toggle or Cmd+Shift+B. Nothing persistent eats
    // website space. AI / My Files / Tools still open as panel
    // overlays from the sidebar footer. The iPhone floating bottom
    // pill + sheet stay iOS-only: on Catalyst a .sheet presents as
    // a centered modal with no swipe-to-dismiss, which stranded the
    // menu open (22:32 report). The remaining actions live in a
    // native Menu (macMoreMenu), which dismisses on outside click
    // like any Mac menu.

    private enum MacSidebarPane { case main, bookmarks, readingList, history }

    /// Panel overlay opened from the Mac sidebar footer (v1.1.19):
    /// AI, My Files, and Tools open as sheets over the browser
    /// instead of switching the whole window away from it.
    private enum MacPanel: String, Identifiable {
        case ai, files, tools
        var id: String { rawValue }
        var title: String {
            switch self {
            case .ai: return "AI"
            case .files: return "My Files"
            case .tools: return "Tools"
            }
        }
    }
    @State private var macPanel: MacPanel? = nil

    // Floating Chrome (v1.1.20, K): the sidebar is hidden by default
    // and slides in as an overlay when summoned; pane + tab-group filter.
    @State private var macSidebarVisible = false
    @State private var macSidebarPane: MacSidebarPane = .main
    @State private var macGroupFilter: UUID? = nil

    /// The live HTTP error on Mac (v1.1.19 mock): shown as a clean
    /// system-standard alert sheet instead of the custom card — the
    /// "429 Too many requests" sheet in the mock. iPhone keeps the card.
    private var macHTTPError: (title: String, message: String)? {
        guard MacSupport.isMac,
              let tab = session.selectedTab,
              let code = tab.httpErrorCode,
              tab.showsStartPage != true else { return nil }
        let info = httpErrorInfo(for: code, language: store.settings.language)
        return (info.title, info.message)
    }
    private var macHTTPAlertLabels: (reload: String, dismiss: String) {
        let labels = errorUILabels(language: store.settings.language)
        return (labels.reload, labels.dismiss)
    }
    private var macHTTPAlertBinding: Binding<Bool> {
        Binding(
            get: { macHTTPError != nil },
            set: { presented in
                if !presented, let tab = session.selectedTab {
                    session.clearHTTPError(for: tab.id)
                }
            }
        )
    }

    /// Floating Chrome (v1.1.20, K): the web page is full-bleed and the
    /// browser chrome floats over it — a pill toolbar at the top center
    /// and the sidebar as a slide-in overlay, summoned by the pill toggle
    /// or Cmd+Shift+B. Nothing persistent eats website space. The find
    /// bar and address suggestions float under the pill; login/autofill
    /// cards and the load-error sheet stay pinned to the bottom, exactly
    /// as in the old Mac layout.
    private var macFloatingView: some View {
        ZStack(alignment: .top) {
            ZStack(alignment: .bottom) {
                macPageLayer
                VStack(spacing: 8) {
                    if let prompt = session.pendingSavePrompt {
                        saveLoginCard(prompt)
                    } else if let offer = session.autofillOffer {
                        autofillCard(offer)
                    }
                    if let tab = session.selectedTab, let code = tab.loadErrorCode {
                        loadErrorSheet(tab: tab, code: code)
                    }
                }
                .padding(.bottom, 10)
            }
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    macFloatingPill
                    if showingFind { findBar }
                    if !addressSuggestions.isEmpty {
                        addressSuggestionList
                            .frame(maxWidth: 640)
                    }
                }
                .frame(maxWidth: MacDesign.floatingPillMaxWidth)
                .padding(.top, 8)
            }
            if macSidebarVisible {
                HStack(spacing: 0) {
                    macSidebar
                        .frame(width: MacDesign.sidebarWidth)
                        .mjrGlassPanel()
                    Color.black.opacity(0.2)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.25)) { macSidebarVisible = false }
                        }
                }
                .frame(maxHeight: .infinity)
                .transition(.move(edge: .leading))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: macSidebarVisible)
        .alert(macHTTPError?.title ?? "", isPresented: macHTTPAlertBinding, presenting: macHTTPError) { _ in
            Button(macHTTPAlertLabels.reload) { session.reload() }
            Button(macHTTPAlertLabels.dismiss, role: .cancel) {}
        } message: { info in
            Text(info.message)
        }
    }

    /// Floating pill toolbar (v1.1.20, K): the same controls as the old
    /// Mac toolbar — sidebar toggle, back/forward, address pill, media,
    /// DevTools, share, tabs, new tab, settings, more menu — in one
    /// centered pill floating over the page.
    /// The page layer shared by the Mac layout: web view, HTTP error
    /// page, start page, and the load-error scrim. Same pieces as the
    /// iPhone ZStack, without the bottom chrome.
    private var macPageLayer: some View {
        ZStack {
            if let tab = session.selectedTab {
                BrowserWebView(session: session, tabID: tab.id, settings: store.browserSettings, interfaceStyle: BrowserSession.webInterfaceStyle(for: store.settings.themeName))
                    .id(tab.id)
                    .background(GeometryReader { proxy in Color.clear.preference(key: WebViewFrameKey.self, value: proxy.frame(in: .global)) })
            }
            if let tab = session.selectedTab, let code = tab.httpErrorCode, tab.showsStartPage != true, !MacSupport.isMac {
                httpErrorView(tab: tab, code: code)
            }
            if session.selectedTab?.showsStartPage == true {
                StartPageView(session: session, onOpenShield: { showingAdBlock = true })
            }
            if let tab = session.selectedTab, tab.loadErrorCode != nil {
                Color.black.opacity(0.25)
                    .ignoresSafeArea()
                    .onTapGesture { session.clearLoadError(for: tab.id) }
            }
        }
        .simultaneousGesture(TapGesture().onEnded {
            addressFocused = false
            findFocused = false
        })
    }

    private var macFloatingPill: some View {
        HStack(spacing: 6) {
            Button { withAnimation(.easeInOut(duration: 0.25)) { macSidebarVisible.toggle() } } label: {
                Image(systemName: "sidebar.left")
                    .font(.body.weight(.semibold))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            Button { session.goBack() } label: {
                Image(systemName: "chevron.left")
                    .font(.body.weight(.semibold))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .disabled(session.selectedTab?.canGoBack != true)
            .opacity(session.selectedTab?.canGoBack == true ? 1 : 0.4)
            Button { session.goForward() } label: {
                Image(systemName: "chevron.right")
                    .font(.body.weight(.semibold))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .disabled(session.selectedTab?.canGoForward != true)
            .opacity(session.selectedTab?.canGoForward == true ? 1 : 0.4)
            addressPill
            if store.browserSettings.mediaDetectionEnabled, !session.detectedMedia.isEmpty, session.selectedTab?.showsStartPage != true {
                Button { showingMedia = true } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "film")
                            .font(.body.weight(.semibold))
                            .frame(width: 32, height: 32)
                        Text("\(session.detectedMedia.count)")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.red, in: Capsule())
                            .offset(x: 4, y: -4)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
            }
            if store.browserSettings.showDevToolsButton, session.selectedTab?.showsStartPage != true {
                Button { showingDevTools = true } label: {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.body.weight(.semibold))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
            }
            Button {
                if let urlString = session.selectedTab?.urlString, let url = URL(string: urlString), url.scheme != nil {
                    shareURLExternally(url)
                }
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.body.weight(.semibold))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .disabled((session.selectedTab?.urlString ?? "").isEmpty)
            .opacity((session.selectedTab?.urlString ?? "").isEmpty ? 0.4 : 1)
            Button { withAnimation(.easeInOut(duration: 0.25)) { macSidebarVisible.toggle() } } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "square.on.square")
                        .font(.body.weight(.semibold))
                        .frame(width: 32, height: 32)
                    Text("\(session.tabs.count)")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.accentColor, in: Capsule())
                        .offset(x: 4, y: -4)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            Button { session.newTab() } label: {
                Image(systemName: "plus")
                    .font(.body.weight(.semibold))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            Button { showingSettingsSheet = true } label: {
                Image(systemName: "gearshape")
                    .font(.body.weight(.semibold))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            macMoreMenu
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .mjrGlassCapsule()
        .shadow(color: .black.opacity(0.25), radius: 12, x: 0, y: 4)
    }

    /// Native Mac menu for the ⋯ actions that have no toolbar button:
    /// a real menu dismisses on outside click, unlike the iOS sheet.
    private var macMoreMenu: some View {
        let host = session.selectedTab?.host ?? ""
        return Menu {
            Button { toggleNightMode() } label: { Label(isNightMode ? "Mode Malam ✓" : "Mode Malam", systemImage: "moon") }
            Button { toggleDesktopUA() } label: { Label(isDesktopUA ? "Mode Desktop ✓" : "Mode Desktop", systemImage: "desktopcomputer") }
            Divider()
            Button { adjustZoom(by: -0.1) } label: { Label("Perkecil tampilan", systemImage: "minus.magnifyingglass") }
            Button { adjustZoom(by: 0.1) } label: { Label("Perbesar tampilan", systemImage: "plus.magnifyingglass") }
            Button { resetZoom() } label: { Label("Reset zoom ke 100%", systemImage: "arrow.counterclockwise") }
                .disabled(host.isEmpty || zoomScale(for: host) == 1.0)
            Divider()
            if !host.isEmpty {
                Button { toggleFreezeTimer(for: host) } label: { Label("Freeze timer di situs ini", systemImage: "timer") }
                Button { toggleCompatMode(for: host) } label: { Label("Mode kompatibilitas di situs ini", systemImage: "play.display") }
            }
            Button { session.printCurrentPage() } label: { Label("Cetak Halaman", systemImage: "printer") }
                .disabled(session.selectedTab?.showsStartPage != false)
            if store.browserSettings.pictureInPicture {
                Button { enterPictureInPicture() } label: { Label("Picture in Picture", systemImage: "pip.enter") }
            }
            Divider()
            Button { openReaderMode() } label: { Label("Mode Baca", systemImage: "book") }
                .disabled(session.selectedTab?.showsStartPage != false)
            Button { showingFind = true } label: { Label("Cari di halaman", systemImage: "magnifyingglass") }
                .disabled(session.selectedTab?.showsStartPage != false)
            Button { session.startSourceDownload() } label: { Label("Unduh Source Web", systemImage: "curlybraces") }
                .disabled(session.selectedTab?.showsStartPage != false)
            Button { showingForensics = true } label: { Label("Rekam Forensik", systemImage: "magnifyingglass.circle") }
                .disabled(session.selectedTab?.showsStartPage != false)
            Button { showingViewSource = true } label: { Label("Lihat Source", systemImage: "doc.text") }
                .disabled(session.selectedTab?.showsStartPage != false)
            Button { showingAdBlock = true } label: { Label("AdBlock & ekstensi", systemImage: "shield") }
            Button { showingPasswords = true } label: { Label("Kata Sandi", systemImage: "key.fill") }
            Button { showingClearData = true } label: { Label("Hapus Data…", systemImage: "trash") }
            Divider()
            Button {
                teraboxPrefillURL = session.selectedTab?.urlString ?? ""
                showingTerabox = true
            } label: { Label("Terabox", systemImage: "icloud.and.arrow.down") }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.body.weight(.semibold))
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    /// Safari-style sidebar: Start Page, tab groups, the open tabs
    /// of the selected group (tap to switch, × to close), and the
    /// saved lists. Tapping a saved row swaps the sidebar to that
    /// list (same views as the iOS sheets, embedded).
    private var macSidebar: some View {
        Group {
            switch macSidebarPane {
            case .main:
                VStack(spacing: 0) {
                    List {
                    Section {
                        HStack {
                            Image(systemName: "safari")
                                .font(.body.weight(.semibold))
                            Text("Browser")
                                .font(.headline)
                            Spacer()
                        }
                        .foregroundStyle(.primary)
                        .padding(.vertical, 2)
                        Button { openStartPageTab() } label: {
                            Label("Start Page", systemImage: "house")
                        }
                    }
                    Section("Tab Groups") {
                        Button { macGroupFilter = nil } label: {
                            HStack {
                                Label("Semua Tab", systemImage: "square.stack.3d.up")
                                Spacer()
                                Text("\(session.tabs.count)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        ForEach(session.groups) { group in
                            Button { macGroupFilter = (macGroupFilter == group.id ? nil : group.id) } label: {
                                HStack {
                                    Circle()
                                        .fill(group.color)
                                        .frame(width: 10, height: 10)
                                    Text(group.name)
                                    Spacer()
                                    Text("\(group.tabIDs.count)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    Section("Tabs") {
                        ForEach(filteredMacTabs) { tab in
                            HStack(spacing: 8) {
                                Button { session.selectedID = tab.id } label: {
                                    HStack(spacing: 8) {
                                        FaviconView(host: tab.host, size: 16, isPrivate: tab.isIncognito)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(tab.displayTitle)
                                                .font(.subheadline)
                                                .lineLimit(1)
                                            Text(tab.host.isEmpty ? "Tab Baru" : tab.host)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Button { session.closeTab(tab.id) } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                            }
                            .listRowBackground(session.selectedID == tab.id ? Color.accentColor.opacity(0.15) : Color.clear)
                            .contextMenu {
                                Button { if let url = URL(string: tab.urlString), !tab.urlString.isEmpty { session.newTab(url: url) } } label: { Label("Duplikat Tab", systemImage: "plus.square.on.square") }
                                Button { session.closeTab(tab.id) } label: { Label("Tutup Tab", systemImage: "xmark") }
                            }
                        }
                        Button { session.newTab() } label: { Label("Tab Baru", systemImage: "plus") }
                    }
                    Section("Saved") {
                        Button { macSidebarPane = .bookmarks } label: { Label("Bookmark", systemImage: "bookmark") }
                        Button { macSidebarPane = .readingList } label: { Label("Daftar Bacaan", systemImage: "book") }
                        Button { macSidebarPane = .history } label: { Label("Riwayat", systemImage: "clock") }
                    }
                    }
                    .listStyle(.sidebar)
                    Divider()
                    macSidebarAppFooter
                }
            case .bookmarks:
                VStack(spacing: 0) {
                    macSidebarBackButton
                    BookmarksView(session: session)
                }
            case .readingList:
                VStack(spacing: 0) {
                    macSidebarBackButton
                    ReadingListView(session: session)
                }
            case .history:
                VStack(spacing: 0) {
                    macSidebarBackButton
                    HistoryView(session: session)
                }
            }
        }
    }

    /// Bottom of the Mac sidebar (v1.1.19 mock): the app title plus
    /// Unduhan / AI / My Files / Tools. Unduhan switches to the
    /// Downloads tab; the other three open as panel overlays instead
    /// of switching the whole window away from the browser.
    private var macSidebarAppFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("MJR Browser")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            HStack(spacing: 8) {
                macSidebarAppButton(title: "Unduhan", systemImage: "arrow.down.circle") {
                    if let exit = onExitToDownloads { exit() } else { dismiss() }
                }
                macSidebarAppButton(title: "AI", systemImage: "sparkles") { macPanel = .ai }
                macSidebarAppButton(title: "My Files", systemImage: "folder") { macPanel = .files }
                macSidebarAppButton(title: "Tools", systemImage: "wrench.and.screwdriver") { macPanel = .tools }
            }
        }
        .padding(12)
        .mjrGlassPanel()
    }

    private func macSidebarAppButton(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 32)
                    .background(Color.mjrSurfaceMuted, in: RoundedRectangle(cornerRadius: 8))
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
    }

    private var macSidebarBackButton: some View {
        HStack {
            Button { macSidebarPane = .main } label: {
                Label("Sidebar", systemImage: "chevron.left")
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// Open tabs visible in the sidebar: the selected group's tabs,
    /// or all tabs when no group is selected.
    private var filteredMacTabs: [BrowserTabState] {
        guard let filter = macGroupFilter else { return session.tabs }
        return session.tabs.filter { $0.groupID == filter }
    }

    /// Select the start-page tab if one is open, else open a new tab.
    private func openStartPageTab() {
        if let start = session.tabs.first(where: { $0.showsStartPage }) {
            session.selectedID = start.id
        } else {
            session.newTab()
        }
    }

    /// Menu grid 3 kolom yang mengalir ke bawah (v1.2.52): semua grup
    /// dalam satu daftar vertikal yang bisa di-scroll — tidak ada lagi
    /// halaman 5 kolom x 2 baris dengan titik-titik halaman.
    private var menuSheet: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 18) {
                    ForEach(menuGroups.flatMap { $0 }) { item in menuGridCell(item) }
                }
                .padding(.horizontal, 10)
            }
            .frame(maxHeight: 340)
            Button { showingMenuSheet = false } label: {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 30)
            }
            .padding(.bottom, 6)
        }
        .padding(.top, 14)
    }

    private func menuGridCell(_ item: MenuGridItem) -> some View {
        Button {
            if item.keepsSheetOpen {
                item.action()
            } else {
                showingMenuSheet = false
                let action = item.action
                DispatchQueue.main.async { action() }
            }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: item.systemImage)
                    .font(.title2)
                    .frame(height: 30)
                Text(item.label)
                    .font(.caption2)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .foregroundStyle(item.isDestructive ? .red : (item.isActive ? .blue : .primary))
        .disabled(!item.isEnabled)
        .opacity(item.isEnabled ? 1 : 0.4)
    }

    /// Grup menu berdasarkan fungsi (Via-style). Ditampilkan sebagai satu
    /// grid 3 kolom yang mengalir ke bawah — urutan grup dipertahankan.
    private var menuGroups: [[MenuGridItem]] {
        let tab = session.selectedTab
        let isStart = tab?.showsStartPage == true
        let host = (tab?.host ?? "").isEmpty ? nil : tab?.host
        let shareURL = (tab?.urlString).flatMap { URL(string: $0) }.flatMap { $0.scheme != nil ? $0 : nil }

        // 1. Umum — same order as Via's first page.
        let general: [MenuGridItem] = [
            MenuGridItem(label: "Mode Malam", systemImage: isNightMode ? "moon.fill" : "moon", isActive: isNightMode) { toggleNightMode() },
            MenuGridItem(label: "Bookmark", systemImage: "bookmark") { showingBookmarks = true },
            MenuGridItem(label: "Riwayat", systemImage: "clock") { showingHistory = true },
            // Riwayat mundur (audit M1): pemicu sheet back-history
            // setelah tombol Back mengambang dihapus di v1.2.44 —
            // long-press pemicunya ikut terhapus bersama tombol itu.
            MenuGridItem(label: "Riwayat Mundur", systemImage: "chevron.left.2", isEnabled: !session.backListItems().isEmpty) { showingBackHistory = true },
            MenuGridItem(label: "Download", systemImage: "arrow.down.circle") {
                if let exit = onExitToDownloads { exit() } else { dismiss() }
            },
            MenuGridItem(label: "Incognito", systemImage: "eye.slash") { session.newTab(isIncognito: true); capturedNotice = "Tab Incognito baru dibuka." },
            MenuGridItem(label: "Bagikan", systemImage: "square.and.arrow.up", isEnabled: shareURL != nil) {
                if let url = shareURL { shareURLExternally(url) }
            },
            MenuGridItem(label: "Tambah favorit", systemImage: "star", isEnabled: !isStart) { addCurrentToBookmarks() },
            MenuGridItem(label: "Mode Desktop", systemImage: "desktopcomputer", isActive: isDesktopUA) { toggleDesktopUA() },
            MenuGridItem(label: "Pengaturan", systemImage: "gearshape") { showingSettingsSheet = true },
        ]

        // 2. Alat halaman: simpan, cari, baca, dan olah halaman ini.
        var tools: [MenuGridItem] = [
            MenuGridItem(label: "Daftar Bacaan", systemImage: "list.bullet") { showingReadingList = true },
            MenuGridItem(label: "Tambah ke Daftar Bacaan", systemImage: "text.badge.plus", isEnabled: !isStart) { addCurrentToReadingList() },
            MenuGridItem(label: "Cari di halaman", systemImage: "magnifyingglass", isEnabled: !isStart) { showingFind = true },
        ]
        if translatedTab == tab?.id {
            tools.append(MenuGridItem(label: "Tampilkan halaman asli", systemImage: "arrow.uturn.backward") { showOriginalPage() })
        } else {
            if #available(iOS 26.0, *) {
                tools.append(MenuGridItem(label: "Terjemahkan halaman", systemImage: "translate", isEnabled: !isStart) { showingTranslate = true })
            }
        }
        tools.append(MenuGridItem(label: "Mode Baca", systemImage: "book", isEnabled: !isStart) { openReaderMode() })
        if store.browserSettings.showDevToolsButton {
            tools.append(MenuGridItem(label: "DevTools", systemImage: "chevron.left.forwardslash.chevron.right") { showingDevTools = true })
        }
        tools.append(MenuGridItem(label: "Minta AI", systemImage: "sparkles") { openAI() })
        tools.append(MenuGridItem(label: "Cari video & media", systemImage: "play.rectangle.on.rectangle") { session.findMedia() })
        tools.append(MenuGridItem(label: "Unduh Source Web", systemImage: "curlybraces", isEnabled: !isStart) { session.startSourceDownload() })
        tools.append(MenuGridItem(label: "Rekam Forensik", systemImage: "magnifyingglass.circle", isEnabled: !isStart) { showingForensics = true })
        tools.append(MenuGridItem(label: "Tangkap Semua", systemImage: "square.and.arrow.down.on.square", isEnabled: !isStart) { showingCaptureAll = true })
        tools.append(MenuGridItem(label: "Unduh Semua Gambar", systemImage: "photo.on.rectangle", isEnabled: !isStart) { downloadAllImages() })
        tools.append(MenuGridItem(label: "Screenshot Halaman", systemImage: "camera.viewfinder", isEnabled: !isStart) { capturePage() })
        tools.append(MenuGridItem(label: "Ekspor Sesi", systemImage: "person.crop.circle.badge.checkmark", isEnabled: !isStart) { exportSession() })
        tools.append(MenuGridItem(label: "Lihat Source", systemImage: "doc.text", isEnabled: !isStart) { showingViewSource = true })
        tools.append(MenuGridItem(label: "Terabox", systemImage: "icloud.and.arrow.down") {
            teraboxPrefillURL = session.selectedTab?.urlString ?? ""
            showingTerabox = true
        })
        tools.append(MenuGridItem(label: "AdBlock & ekstensi", systemImage: "shield") { showingAdBlock = true })
        tools.append(MenuGridItem(label: "Kata Sandi", systemImage: "key.fill") { showingPasswords = true })
        tools.append(MenuGridItem(label: "Hapus Data…", systemImage: "trash") { showingClearData = true })

        // 3. Navigasi & tab.
        let navigation: [MenuGridItem] = [
            MenuGridItem(label: "Beranda", systemImage: "house") { session.resetTab(session.selectedID) },
            MenuGridItem(label: "Tab Baru", systemImage: "plus") { session.newTab() },
            MenuGridItem(label: "Maju", systemImage: "chevron.right", isEnabled: tab?.canGoForward == true) { session.goForward() },
            MenuGridItem(label: "Riwayat maju", systemImage: "list.bullet", isEnabled: tab?.canGoForward == true) { showingForwardHistory = true },
            MenuGridItem(label: "Fokus ke Alamat", systemImage: "magnifyingglass.circle") { focusAddressBar() },
            MenuGridItem(label: "Muat Ulang", systemImage: "arrow.clockwise", isEnabled: !isStart) { session.reload() },
            MenuGridItem(label: "Muat Ulang Penuh", systemImage: "arrow.clockwise.circle", isEnabled: !isStart) { session.hardReload() },
            MenuGridItem(label: "Tutup tab", systemImage: "xmark", isDestructive: true) {
                if let id = tab?.id { session.closeTab(id) }
            },
        ]

        // 4. Situs ini: per-site toggles, zoom, PiP, dan cetak.
        var site: [MenuGridItem] = []
        if let host {
            let frozen = hostMatches(host, in: store.browserSettings.freezeTimerHosts)
            site.append(MenuGridItem(label: frozen ? "Freeze timer di situs ini ✓" : "Freeze timer di situs ini", systemImage: "timer", isActive: frozen) { toggleFreezeTimer(for: host) })
            let compat = hostMatches(host, in: store.browserSettings.drmCompatHosts)
            site.append(MenuGridItem(label: compat ? "Mode kompatibilitas di situs ini ✓" : "Mode kompatibilitas di situs ini", systemImage: "play.display", isActive: compat) { toggleCompatMode(for: host) })
            if !isStart {
                site.append(MenuGridItem(label: "Perkecil tampilan", systemImage: "minus.magnifyingglass") { adjustZoom(by: -0.1) })
                site.append(MenuGridItem(label: "Perbesar tampilan", systemImage: "plus.magnifyingglass") { adjustZoom(by: 0.1) })
                site.append(MenuGridItem(label: "Reset zoom ke 100%", systemImage: "arrow.counterclockwise", isEnabled: zoomScale(for: host) != 1.0) { resetZoom() })
            }
        }
        if store.browserSettings.pictureInPicture {
            site.append(MenuGridItem(label: "Picture in Picture", systemImage: "pip.enter") { enterPictureInPicture() })
        }
        site.append(MenuGridItem(label: "Cetak Halaman", systemImage: "printer", isEnabled: !isStart) { session.printCurrentPage() })

        return [general, tools, navigation, site]
    }

    private var isNightMode: Bool {
        ["dark", "metro", "breeze", "highContrast", "premiumDark"].contains(store.settings.themeName)
    }

    /// Power item 5: all images -> one ZIP.
    private func downloadAllImages() {
        session.downloadAllImages { msg in
            self.capturedNotice = msg
        }
    }

    /// Power item 4: full-page PDF (createPDF) + visible-area PNG.
    private func capturePage() {
        guard let webView = session.webViews[session.selectedID] else { return }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        let stamp = f.string(from: Date())
        let dir = DownloadStore.downloadsDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        webView.createPDF { result in
            switch result {
            case .success(let data):
                let pdfURL = dir.appendingPathComponent("Halaman-" + stamp + ".pdf")
                try? data.write(to: pdfURL)
                webView.takeSnapshot(with: nil) { image, _ in
                    var note = "Tersimpan: " + pdfURL.lastPathComponent
                    if let image, let png = image.pngData() {
                        let pngURL = dir.appendingPathComponent("Halaman-" + stamp + ".png")
                        try? png.write(to: pngURL)
                        note += " + " + pngURL.lastPathComponent + " (PNG = tampilan saat ini)"
                    }
                    note += " (tab Files → Downloads)"
                    self.capturedNotice = note
                    self.pageCaptureURL = pdfURL
                    self.showingPageCapture = true
                }
            case .failure:
                self.capturedNotice = "Gagal membuat PDF halaman."
            }
        }
    }

    /// Power item 2: export this tab's own login session (cookies +
    /// local/session storage) as an importable JSON file.
    private func exportSession() {
        session.exportStorage { url in
            if let url {
                self.sessionExportURL = url
                self.showingSessionExport = true
            } else {
                self.capturedNotice = "Gagal mengekspor sesi."
            }
        }
    }

    private func toggleNightMode() {
        store.settings.themeName = isNightMode ? "premiumLight" : "premiumDark"
        store.save()
    }

    private var isDesktopUA: Bool {
        store.browserSettings.userAgentPreset == UserAgentPreset.mac.rawValue
    }

    private func toggleDesktopUA() {
        store.browserSettings.userAgentPreset = isDesktopUA ? UserAgentPreset.default.rawValue : UserAgentPreset.mac.rawValue
        store.saveBrowserSettings()
        if session.selectedTab?.showsStartPage != true { session.reload() }
    }

    private func focusAddressBar() {
        session.chromeCollapsed = false
        if let tab = session.selectedTab { addressDraft = tab.urlString }
        isEditingAddress = true
        addressFocused = true
    }

    private func shareURLExternally(_ url: URL) {
        // The menu sheet is still dismissing when this runs; presenting
        // from its view controller fails silently, so wait until it is
        // gone and resolve the top controller then.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            guard let top = self.mjrTopViewController() else { return }
            let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            if let popover = activity.popoverPresentationController,
               let window = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows })
                .first(where: { $0.isKeyWindow }) {
                popover.sourceView = window
                popover.sourceRect = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
            top.present(activity, animated: true)
        }
    }

    private func mjrTopViewController() -> UIViewController? {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return nil }
        while let presented = top.presentedViewController { top = presented }
        return top
    }

    /// Keyboard shortcuts kept from the old overflow Menu (Cmd+T/R/L/F/D/W/]/P and zoom).
    /// Diperluas v1.2.0+1: perintah menu bar macOS (Cmd+N/J/,/1…5/Shift+B)
    /// dibawa ke sini supaya keyboard iPad/iPhone dapat akses cepat yang
    /// sama — tombol ini hanya hidup di floatingNavBar iPhone/iPad, jadi
    /// di Catalyst tidak ada dobel dengan MJRCommands. Cmd+Option+Panah
    /// pindah tab browser (Chrome-style; Cmd+1…5 sudah dipakai pindah
    /// tab app, jadi nomor tidak dipakai buat tab browser).
    private var menuKeyboardShortcuts: some View {
        VStack {
            Button { session.newTab() } label: { EmptyView() }.keyboardShortcut("t", modifiers: .command)
            Button { if session.selectedTab?.showsStartPage != true { session.reload() } } label: { EmptyView() }.keyboardShortcut("r", modifiers: .command)
            Button { if session.selectedTab?.showsStartPage != true { session.hardReload() } } label: { EmptyView() }.keyboardShortcut("r", modifiers: [.command, .shift])
            Button { focusAddressBar() } label: { EmptyView() }.keyboardShortcut("l", modifiers: .command)
            Button { if session.selectedTab?.showsStartPage != true { showingFind = true } } label: { EmptyView() }.keyboardShortcut("f", modifiers: .command)
            Button { addCurrentToBookmarks() } label: { EmptyView() }.keyboardShortcut("d", modifiers: .command)
            Button { if session.selectedTab?.canGoForward == true { session.goForward() } } label: { EmptyView() }.keyboardShortcut("]", modifiers: .command)
            Button { if session.selectedTab?.canGoBack == true { session.goBack() } } label: { EmptyView() }.keyboardShortcut("[", modifiers: .command)
            Button { if let id = session.selectedTab?.id { session.closeTab(id) } } label: { EmptyView() }.keyboardShortcut("w", modifiers: .command)
            if let host = session.selectedTab?.host, !host.isEmpty, session.selectedTab?.showsStartPage != true {
                Button { adjustZoom(by: -0.1) } label: { EmptyView() }.keyboardShortcut("-", modifiers: .command)
                Button { adjustZoom(by: 0.1) } label: { EmptyView() }.keyboardShortcut("=", modifiers: .command)
                Button { resetZoom() } label: { EmptyView() }.keyboardShortcut("0", modifiers: .command)
            }
            Button { if session.selectedTab?.showsStartPage != true { session.printCurrentPage() } } label: { EmptyView() }.keyboardShortcut("p", modifiers: .command)
            Button { session.reopenClosedTab() } label: { EmptyView() }.keyboardShortcut("t", modifiers: [.command, .shift])
            Button { if session.selectedTab?.showsStartPage != true { showingDevTools = true } } label: { EmptyView() }.keyboardShortcut("i", modifiers: [.command, .option])
            Button { session.selectNextTab() } label: { EmptyView() }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button { session.selectPreviousTab() } label: { EmptyView() }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            // Perintah menu bar macOS, dikirim lewat NotificationCenter
            // seperti MJRCommands — observer-nya di ContentView /
            // BrowserView aktif juga di iOS (di sana notifikasi ini
            // tidak pernah dikirim, sampai tombol ini mengirimnya).
            Button { NotificationCenter.default.post(name: .mjrNewDownload, object: nil) } label: { EmptyView() }.keyboardShortcut("n", modifiers: .command)
            Button { NotificationCenter.default.post(name: .mjrSelectTab, object: nil, userInfo: ["tab": "downloads"]) } label: { EmptyView() }.keyboardShortcut("j", modifiers: .command)
            Button { NotificationCenter.default.post(name: .mjrOpenSettings, object: nil) } label: { EmptyView() }.keyboardShortcut(",", modifiers: .command)
            Button { NotificationCenter.default.post(name: .mjrSelectTab, object: nil, userInfo: ["tab": "downloads"]) } label: { EmptyView() }.keyboardShortcut("1", modifiers: .command)
            Button { NotificationCenter.default.post(name: .mjrSelectTab, object: nil, userInfo: ["tab": "browser"]) } label: { EmptyView() }.keyboardShortcut("2", modifiers: .command)
            Button { NotificationCenter.default.post(name: .mjrSelectTab, object: nil, userInfo: ["tab": "ai"]) } label: { EmptyView() }.keyboardShortcut("3", modifiers: .command)
            Button { NotificationCenter.default.post(name: .mjrSelectTab, object: nil, userInfo: ["tab": "files"]) } label: { EmptyView() }.keyboardShortcut("4", modifiers: .command)
            Button { NotificationCenter.default.post(name: .mjrSelectTab, object: nil, userInfo: ["tab": "tools"]) } label: { EmptyView() }.keyboardShortcut("5", modifiers: .command)
            // Di iOS tidak ada efek tampak (sidebar Mac hanya dirender
            // di layout Mac); di Catalyst tombol ini tidak ada karena
            // floatingNavBar hanya dipakai layout iPhone/iPad — yang
            // jalan di sana perintah menu bar MJRCommands.
            Button { NotificationCenter.default.post(name: .mjrToggleSidebar, object: nil) } label: { EmptyView() }.keyboardShortcut("b", modifiers: [.command, .shift])
        }
        .opacity(0)
    }
    @State private var aiContext: (title: String, url: String, text: String)?
    @State private var capturedNotice: String?
    @State private var showingPasswords = false
    @State private var showingAutofillPicker = false
    @FocusState private var addressFocused: Bool
    @FocusState private var findFocused: Bool

    // iPhone layout (v1.1.18 fix): this ZStack used to live inline in
    // `body` next to the Mac branch; the combined expression grew too
    // big for the Swift type-checker ("try breaking up the expression
    // into distinct sub-expressions", exit 65, all 3 v1.1.18 jobs).
    // Hoisting it into its own function keeps `body` small enough.
    // v1.2.46: chromeDrop (turun pil saat tab bar sembunyi, khusus
    // Bening) dihapus bersama Bening — tab bar sistem yang sembunyi
    // sudah mengecilkan safe area, jadi pil turun sendiri.
    private func iphoneBrowserView(bottomSafeInset: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            Color.clear.ignoresSafeArea()
        ZStack {
            if let tab = session.selectedTab {
                BrowserWebView(session: session, tabID: tab.id, settings: store.browserSettings, interfaceStyle: BrowserSession.webInterfaceStyle(for: store.settings.themeName))
                    .id(tab.id)
                    .background(GeometryReader { proxy in Color.clear.preference(key: WebViewFrameKey.self, value: proxy.frame(in: .global)) })
            }
            if let tab = session.selectedTab, let code = tab.httpErrorCode, tab.showsStartPage != true {
                httpErrorView(tab: tab, code: code)
            }
            if session.selectedTab?.showsStartPage == true {
                StartPageView(session: session, onOpenShield: { showingAdBlock = true })
            }
        }
        // v1.2.58: cadangkan ruang tetap setinggi pil kecil di bawah
        // halaman (model Safari) — web view berakhir di atas zona pil,
        // jadi bar bawah web tidak lagi duduk di bawah pil kecil.
        .padding(.bottom, reservedBottomSpace)
        // Tap the page (web page or start page) hides the keyboard:
        // scoped to the page layer only, never the chrome below —
        // a blanket gesture would also fire on taps in the address
        // pill and unfocus it instantly (the BrowserAI/AI-tab
        // lesson). simultaneousGesture keeps the page's own taps
        // (links, buttons, text selection) working.
        .simultaneousGesture(TapGesture().onEnded {
            addressFocused = false
            findFocused = false
        })
        // v1.2.59: latar zona ruang tetap — material toolbar sistem
        // seperti Safari (bukan putih polos, bukan transparan kosong):
        // zona ini selalu punya latar toolbar, pil melayang di atasnya.
        // Tinggi sama dengan reservasi, konstan, tanpa hit-testing.
        Rectangle()
            .fill(.bar)
            .frame(height: reservedBottomSpace)
            .allowsHitTesting(false)
        // Dim the page behind the load-error sheet (Opsi D):
        // tapping outside the sheet dismisses it, like Tutup.
        // The chrome VStack below stays above the scrim.
        if let tab = session.selectedTab, tab.loadErrorCode != nil {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { session.clearLoadError(for: tab.id) }
        }
        // No bottom safe-area inset here on purpose: the page must
        // paint to the physical bottom edge so its content shows
        // through the translucent tab bar. Scroll clearance for the
        // navbar comes from the web view's own scroll insets
        // (see applyScrollInsets), which pad scrolling without
        // shrinking the layout viewport.
        VStack(spacing: 8) {
            if showingFind { findBar }
            // Floating buttons above the pill (media + DevTools):
            // side by side in one row, with 100pt clearance below
            // it, so the buttons never cover a page bottom bar
            // the lift script raised above the pill. A vertical
            // stack would reach the height where tall sheets put
            // their close button (GitHub's X, 23:11), so the pair
            // stays one button tall. 100pt = lift (chrome + 8)
            // + tallest usual bar (84) + gap (8), minus the offset
            // the buttons already had above the pill. The wrapper
            // only exists while a button shows, so hidden buttons
            // add no dead space.
            // The row also hides while the chrome is collapsed
            // (scroll down) and returns with it, so a scrolled-down
            // page is fully clean: no pill, no buttons.
            if !session.chromeCollapsed && ((store.browserSettings.mediaDetectionEnabled && !session.detectedMedia.isEmpty && session.selectedTab?.showsStartPage != true) || (store.browserSettings.showDevToolsButton && session.selectedTab?.showsStartPage != true)) {
                HStack(spacing: 8) {
                    Spacer()
            // Floating media button: appears automatically when the
            // page scan found downloadable media (Instagram,
            // Facebook, X, TikTok…).
            if store.browserSettings.mediaDetectionEnabled, !session.detectedMedia.isEmpty, session.selectedTab?.showsStartPage != true {
                Button { showingMedia = true } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "film")
                                .font(.body.weight(.semibold))
                                .frame(width: 44, height: 44)
                                .mjrGlassDisc()
                            Text("\(session.detectedMedia.count)")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Color.red, in: Capsule())
                                .offset(x: 4, y: -4)
                        }
                    }
                    .foregroundStyle(.primary)
            }
            // Floating DevTools button (DevSnoop-style): only when
            // the setting is on and a real page is open.
            if store.browserSettings.showDevToolsButton, session.selectedTab?.showsStartPage != true {
                Button { showingDevTools = true } label: {
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .mjrGlassDisc()
                    }
                    .foregroundStyle(.primary)
            }
                }
                .padding(.trailing, 4)
                .padding(.bottom, session.floatingButtonsClearance())
                .transition(.opacity.combined(with: .scale(scale: 0.8)).combined(with: .move(edge: .bottom)))
            }
            if let prompt = session.pendingSavePrompt {
                saveLoginCard(prompt)
            } else if let offer = session.autofillOffer {
                autofillCard(offer)
            }
            if let tab = session.selectedTab, let code = tab.loadErrorCode {
                loadErrorSheet(tab: tab, code: code)
            }
            if !addressSuggestions.isEmpty {
                addressSuggestionList
            }
            floatingNavBar
        }
        // Lift the chrome above the tab bar by the real bottom
        // safe-area inset, so the searchbar stays above the tab bar
        // while the page still paints to the physical bottom edge.
        // Bingkai terukur (NavBarFrameReader) mengikuti posisi chrome,
        // jadi clearance lift script menyesuaikan sendiri.
        // v1.2.57: asumsi v1.2.46 ("safe area mengecil dan pil ikut
        // turun sendiri saat tab bar sembunyi") SALAH di perangkat:
        // log probe pillTop=714,67 — pil tetap ~34pt di atas tepi
        // bawah dan menimpa tengah tab bar web. Saat tab bar sistem
        // disembunyikan (opsi auto-hide nyala + pil menciut), pil
        // diturunkan eksplisit sampai 6pt dari tepi bawah fisik
        // (margin visual yang sama dengan +6 di atas); saat tab bar
        // muncul, padding kembali penuh supaya pil tetap di atasnya.
        .padding(.bottom, (store.browserSettings.autoHideTabBarOnScroll && store.tabBarHiddenByScroll) ? 6 : bottomSafeInset + 6)
        .animation(.spring(response: 0.5, dampingFraction: 0.9, blendDuration: 0), value: session.chromeCollapsed)
        }
    }

    // Session wiring, extracted from body (v1.1.18): assigning the
    // session callbacks and applying settings is a plain method so
    // the .onAppear closure in body stays one line — the giant
    // closure was part of why the compiler could not type-check body.
    private func configureSession(geo: GeometryProxy) {
        // The AI agent tools reach the live tabs through the store.
        store.browserSession = session
        // Handoff URL dari sidebar aplikasi Mac (Terbaru/Favorit,
        // v1.1.20 Fase 3): navigasikan tab aktif ke URL itu sekali,
        // lalu bersihkan supaya tidak diulang tiap muncul.
        if let pending = store.pendingBrowserURL, let url = URL(string: pending) {
            store.pendingBrowserURL = nil
            session.navigateSelected(to: url)
        }
        // Chrome clearance for scroll + bottom-bar lift, from the
        // measured stack height (see refreshBottomInset).
        bottomSafeInset = geo.safeAreaInsets.bottom
        refreshBottomInset()
        session.onDownloadCaptured = { url, suggestedName in
            let item = store.addItem(urlString: url.absoluteString, fileName: suggestedName)
            capturedNotice = item == nil ? "Link captured, but the URL was rejected." : "Download added: \(item?.fileName ?? url.lastPathComponent)"
        }
        session.onMediaFound = { urls in
            showingMedia = urls.isEmpty ? false : true
            if urls.isEmpty { capturedNotice = "No playable media found on this page." }
        }
        session.onSourceDownloadStarted = { showingSourceDownload = true }
        session.onDevToolsMessage = { [weak session] tabID, body in
            guard let session else { return }
            DevToolsRouter.handle(session: session, tabID: tabID, body: body)
        }
        // Izin kamera/mikrofon per origin (audit v1.2.46 browser M5):
        // coordinator bertanya ke settings lewat closure ini, dan
        // "Selalu Izinkan" disimpan kembali ke settings.
        session.mediaPermissionGranted = { [weak store] host, camera, mic in
            guard let store else { return false }
            return store.browserSettings.isMediaGranted(host: host, camera: camera, mic: mic)
        }
        session.onMediaPermissionRemember = { [weak store] host, camera, mic in
            guard let store else { return }
            store.browserSettings.rememberMediaGranted(host: host, camera: camera, mic: mic)
            store.saveBrowserSettings()
        }
        session.onLoginMessage = { [weak session, weak store] tabID, body in
            guard let session, let store else { return }
            // Only the selected tab may prompt or offer; background
            // tabs stay silent.
            guard tabID == session.selectedID else { return }
            guard let type = body["type"] as? String,
                  let rawHost = body["host"] as? String, !rawHost.isEmpty else { return }
            let host = PasswordStore.normalizeHost(rawHost)
            if type == "detected" {
                guard !session.autofillSilenced else { return }
                let matches = store.passwords.logins(forHost: host)
                guard !matches.isEmpty else { return }
                guard PasswordStore.hostMatches(page: PasswordStore.normalizeHost(session.selectedTab?.host ?? ""), saved: host) else { return }
                session.autofillOffer = AutofillOffer(host: host, logins: matches)
                return
            }
            guard type == "submitted",
                  let username = body["username"] as? String,
                  let password = body["password"] as? String, !password.isEmpty else { return }
            // Host yang dilaporkan halaman HARUS cocok dengan host tab
            // yang sebenarnya dimuat (status native, bukan klaim
            // halaman): skrip halaman/XSS tidak boleh meminta
            // penyimpanan kredensial penyerang atas nama host korban
            // yang nantinya terisi-otomatis di situs asli (audit M3).
            // Pola yang sama dengan jalur "detected" di atas.
            guard PasswordStore.hostMatches(page: PasswordStore.normalizeHost(session.selectedTab?.host ?? ""), saved: host) else { return }
            // The form was submitted: the fill suggestion has done
            // its job (or the user typed by hand). Drop it so it
            // never sits on top of the logged-in page.
            session.autofillOffer = nil
            let key = PasswordStore.declinedKey(host: host, username: username, password: password)
            guard !session.declinedSaveKeys.contains(key) else { return }
            if let existing = store.passwords.logins.first(where: { PasswordStore.normalizeHost($0.host) == host && $0.username == username }),
               store.passwords.password(for: existing) == password { return }
            if let prompt = session.pendingSavePrompt,
               prompt.host == host, prompt.username == username, prompt.password == password { return }
            session.pendingSavePrompt = SaveLoginPrompt(host: host, username: username, password: password)
        }
        session.onBlockStatsMessage = { [weak session, weak store] tabID, body in
            guard let session, let store else { return }
            if session.tabs.first(where: { $0.id == tabID })?.isIncognito == true { return }
            guard store.browserSettings.adBlockEnabled else { return }
            guard let urlString = body["url"] as? String,
                  let pageHost = body["page"] as? String, !pageHost.isEmpty,
                  let url = URL(string: urlString) else { return }
            store.blockStats.recordIfBlocked(pageHost: pageHost, url: url, settings: store.browserSettings)
        }
        session.onHistoryRecord = { [weak store] title, url in
            store?.recordHistory(title: title, urlString: url)
        }
        session.onBookmarkAdd = { [weak store] url, title in
            guard let store else { return }
            guard !store.browserSettings.bookmarks.contains(where: { $0.urlString == url }) else {
                capturedNotice = "Sudah ada di favorit."
                return
            }
            store.browserSettings.bookmarks.append(BrowserBookmark(title: title.isEmpty ? url : title, urlString: url))
            store.saveBrowserSettings()
            capturedNotice = "Ditambah ke favorit."
        }
        session.onReadingListAdd = { [weak store] url, title in
            guard let store else { return }
            let added = store.addReadingList(title: title.isEmpty ? url : title, urlString: url)
            capturedNotice = added ? "Ditambahkan ke daftar bacaan." : "Sudah ada di daftar bacaan."
        }
        session.onTeraboxShare = { url in
            teraboxPrefillURL = url
            showingTerabox = true
        }
        session.applyRulesAndScripts(settings: store.browserSettings)
        session.applyMediaPlaybackSettings(store.browserSettings)
        if let tab = session.selectedTab { addressDraft = collapsedAddressText(for: tab.urlString) }
    }

    // The Mac/iPhone branch, extracted from body (v1.1.18, third
    // fix): the if/else between two view types inside body's
    // GeometryReader was what the compiler could not type-check —
    // AnyView around the branches did not help. Behind this
    // function's opaque return type the branch is invisible to body.
    private func browserContent(geo: GeometryProxy) -> some View {
        if MacSupport.isMac {
            // macOS (Catalyst, v1.1.20 Floating Chrome, K): full-bleed
            // page + floating pill toolbar + slide-in sidebar overlay.
            // The iPhone floating bottom pill + ⋯ sheet stay iOS-only.
            AnyView(macFloatingView)
        } else {
            AnyView(iphoneBrowserView(bottomSafeInset: geo.safeAreaInsets.bottom))
        }
    }

    // The browser chrome + lifecycle modifiers, extracted from body
    // (v1.1.18, third fix): the single ~220-line chained expression
    // was more than the compiler could type-check once the Mac
    // branch was added. Each piece is its own small expression now.
    private func browserBase(geo: GeometryProxy) -> some View {
        browserContent(geo: geo)
        .ignoresSafeArea(edges: .bottom)
        .overlay(alignment: .top) {
            if let notice = capturedNotice {
                Text(notice)
                    .font(.subheadline).padding(.horizontal, 14).padding(.vertical, 8)
                    .mjrGlassCapsule()
                    .padding(.top, 8)
                    .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { capturedNotice = nil } }
            }
        }
        .overlay {
            if showingSiteInfo {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.001)
                        .ignoresSafeArea()
                        .onTapGesture { showingSiteInfo = false }
                    siteInfoPopup
                }
            }
        }
        .onAppear { configureSession(geo: geo) }
        // v1.2.42: teruskan sinyal pil-menciut ke store untuk opsi
        // sembunyikan tab bar saat scroll (ContentView membaca flag
        // ini; hanya berpengaruh saat opsinya nyala + tab Browser).
        .onChange(of: session.chromeCollapsed) {
            store.tabBarHiddenByScroll = $0
            // v1.2.52: pil menciut/mengembang mengubah tinggi chrome —
            // ukur ulang + dorong geometri segar ke halaman supaya tab
            // bar web ikut turun ke atas pil kecil saat scroll down,
            // dan kembali ke atas pil besar saat normal. Berlaku umum
            // untuk semua web yang punya tab bar/navbar/floating bar.
            refreshChromeOverlap(force: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .mjrToggleSidebar)) { _ in
            withAnimation(.easeInOut(duration: 0.25)) { macSidebarVisible.toggle() }
        }
        .onChange(of: store.pendingBrowserURL) { pending in
            if let pending, let url = URL(string: pending) {
                store.pendingBrowserURL = nil
                session.navigateSelected(to: url)
            }
        }
        .onReceive(store.$browserSettings.dropFirst()) { settings in
            store.saveBrowserSettings()
            if session.skipNextReload {
                session.skipNextReload = false
                session.applyZoomToCurrent()
                return
            }
            // Reload only after the new scripts are registered: the
            // compile runs on a background queue, and a reload issued
            // before it finishes loads the document with the PREVIOUS
            // script set, so a just-flipped switch (e.g. Lewati timer)
            // looks dead until the next reload.
            session.applyRulesAndScripts(settings: settings) {
                session.applyMediaPlaybackSettings(settings)
                session.reload()
            }
        }
        // Theme change: push the new color scheme to every web view
        // and reload the open page so sites like Google re-evaluate
        // prefers-color-scheme instead of keeping the old theme.
        .onChange(of: store.settings.themeName) { _ in
            session.applyWebInterfaceStyle(BrowserSession.webInterfaceStyle(for: store.settings.themeName))
            if session.selectedTab?.showsStartPage != true { session.reload() }
        }
        // Save open tabs when the app backgrounds or the browser
        // closes, so a swipe-out-of-recents restart restores them.
        .onChange(of: scenePhase) { phase in
            if phase != .active { session.saveTabs() }
        }
        .onChange(of: isEditingAddress) { editing in
            session.suppressChromeCollapse = editing
            if editing { session.chromeCollapsed = false }
        }
        .onChange(of: session.selectedID) { _ in
            session.chromeCollapsed = false
            session.pendingSavePrompt = nil
            session.autofillOffer = nil
            session.autofillSilenced = false
            showingAutofillPicker = false
        }
        .onChange(of: geo.safeAreaInsets.bottom) { bottomSafeInset = $0; refreshBottomInset() }
        .onPreferenceChange(ChromeStackHeightKey.self) { chromeStackHeight = $0; if session.chromeCollapsed, abs($0 - collapsedChromeHeight) > 0.5 { collapsedChromeHeight = $0 }; refreshBottomInset() }
        .onPreferenceChange(WebViewFrameKey.self) { webViewFrame = $0; refreshChromeOverlap() }
        .onPreferenceChange(NavBarFrameKey.self) { navBarFrame = $0; refreshChromeOverlap() }
        .onDisappear { session.saveTabs() }
    }

    // The sheet presentations, extracted from body (v1.1.18, third fix).
    private func browserSheets<V: View>(_ view: V) -> some View {
        view
        .onChange(of: showingDevTools) { open in
            // Panel DevTools dibuka/ditutup: beri tahu bridge di
            // halaman apakah body respons boleh di-clone (audit M2).
            session.devToolsCollect = open
            session.pushDevToolsCollectToSelected()
        }
        .onChange(of: session.selectedID) { _ in session.pushDevToolsCollectToSelected() }
        .alert("Izinkan kamera / mikrofon?", isPresented: Binding(get: { session.pendingMediaPermission != nil }, set: { if !$0 { session.pendingMediaPermission?.answer(granted: false, remember: false) } }), presenting: session.pendingMediaPermission) { request in
            Button("Izinkan Sekali") { request.answer(granted: true, remember: false) }
            if !request.isIncognito {
                Button("Selalu Izinkan Situs Ini") { request.answer(granted: true, remember: true) }
            }
            Button("Tolak", role: .cancel) { request.answer(granted: false, remember: false) }
        } message: { request in
            let kinds = [request.needsCamera ? "kamera" : nil, request.needsMic ? "mikrofon" : nil].compactMap { $0 }.joined(separator: " dan ")
            Text("\(request.host) meminta akses \(kinds).\(request.isIncognito ? " Tab samaran: keputusan tidak diingat." : "")")
        }
        .sheet(item: $macPanel) { panel in
            NavigationStack {
                Group {
                    switch panel {
                    case .ai: AIChatView()
                    case .files: DownloadedFilesView()
                    case .tools: ToolsHubView()
                    }
                }
                .navigationTitle(panel.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Selesai") { macPanel = nil } } }
            }
        }
        .sheet(isPresented: $showingAdBlock) {
            AdBlockPanelView()
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingPasswords) {
            NavigationStack {
                PasswordsView(onFill: { login in
                    showingPasswords = false
                    Task {
                        guard await BiometricAuth.authenticate(reason: "Isi login tersimpan untuk \(login.host)") else { return }
                        fillLogin(login)
                    }
                })
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Selesai") { showingPasswords = false } } }
            }
            .mjrSheetGlass()
            .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingAutofillPicker) {
            if let offer = session.autofillOffer {
                NavigationStack {
                    List(offer.logins) { login in
                        Button {
                            showingAutofillPicker = false
                            Task {
                                guard await BiometricAuth.authenticate(reason: "Isi login tersimpan untuk \(offer.host)") else { return }
                                fillLogin(login)
                            }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(login.username.isEmpty ? "(tanpa nama pengguna)" : login.username)
                                Text(offer.host).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .navigationTitle("Pilih login")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Batal") { showingAutofillPicker = false } } }
                }
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
            }
        }
        .sheet(isPresented: $showingCookies) {
            CookiesView(dataStore: cookieStore, host: currentCleanHost)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingSiteConfig) {
            SiteConfigView(host: currentCleanHost)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingMedia) {
            DetectedMediaView(session: session, pageURL: session.selectedTab?.urlString ?? "")
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingSourceDownload) {
            if let downloader = session.sourceDownload {
                SourceDownloadSheet(downloader: downloader)
                    .mjrSheetGlass()
                    .scrollContentBackground(.hidden)
            }
        }
        .sheet(isPresented: $showingForensics) {
            ForensicsView(session: session)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingCaptureAll) {
            CaptureAllView(session: session, pageURL: session.selectedTab?.urlString ?? "")
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingViewSource) {
            ViewSourceView(session: session)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingSessionExport) {
            if let url = sessionExportURL { ShareLink(item: url) { Label("Bagikan sesi", systemImage: "square.and.arrow.up") }.presentationDetents([.medium]) }
        }
        .sheet(isPresented: $showingPageCapture) {
            if let url = pageCaptureURL { ShareLink(item: url) { Label("Bagikan hasil tangkapan", systemImage: "square.and.arrow.up") }.presentationDetents([.medium]) }
        }
        .sheet(isPresented: $showingTerabox) {
            TeraboxView(initialLink: teraboxPrefillURL)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .fullScreenCover(isPresented: $showingOverview) {
            TabOverviewView(session: session, onAskAI: {
                showingOverview = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { openAI() }
            })
        }
        .sheet(isPresented: $showingAI) {
            if let ctx = aiContext {
                AskAIView(pageTitle: ctx.title, pageURL: ctx.url, pageText: ctx.text) { url in
                    session.newTab(url: url)
                }
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
            }
        }
        .sheet(isPresented: $showingDevTools) {
            DevToolsView(session: session)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
                .presentationDetents([.fraction(0.65), .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingHistory) {
            HistoryView(session: session)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingBackHistory) {
            BackForwardHistoryView(session: session, forward: false)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingForwardHistory) {
            BackForwardHistoryView(session: session, forward: true)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingBookmarks) {
            BookmarksView(session: session)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingClearData) {
            ClearDataView()
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingReader) {
            ReaderView(title: readerTitle, articleHTML: readerHTML)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingTranslate) {
            TranslateView { lang, name in
                showingTranslate = false
                openTranslate(lang: lang, name: name)
            }
            .mjrSheetGlass()
            .scrollContentBackground(.hidden)
        }
        .sheet(isPresented: $showingReadingList) {
            ReadingListView(session: session)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
    }

    var body: some View {
        // GeometryReader reads the REAL bottom safe-area inset (which
        // accounts for the tab bar) before anything ignores it, so the
        // navbar can be lifted exactly above the tab bar.
        GeometryReader { geo in
            browserSheets(browserBase(geo: geo))
        }
        // The keyboard must not lift the chrome: the bottom lift follows
        // geo.safeAreaInsets.bottom, which grows by the keyboard height,
        // so the searchbar rode to mid-screen and covered the page.
        // Ignore the keyboard safe area — except while the address field
        // or the find bar is being typed in, since those live in the
        // bottom chrome and must stay visible above the keyboard.
        .ignoresSafeArea(isEditingAddress || showingFind ? [] : .keyboard)
    }
    // MARK: Floating transparent navbar (Safari-style: back / address pill / tabs / menu) — no background fill, the page shows through.
    // The chrome icons use .primary, not the accent tint: they must
    // read on both dark and light backgrounds (white on dark, black
    // on light) instead of staying fixed blue in every theme.
    private var floatingNavBar: some View {
        HStack(spacing: 10) {
            if session.chromeCollapsed {
                Spacer()
                collapsedHostPill
                Spacer()
            } else {
            // v1.2.48: cakram Back ditampilkan lagi atas permintaan
            // user (membalik penghapusan v1.2.44). Hanya di state
            // expanded; collapsed tetap pil kecil saja. Ketuk =
            // mundur; tekan lama = sheet riwayat-mundur (kalau
            // riwayat kosong, tekan lama ikut mundur supaya ketukan
            // lambat tidak hilang begitu saja).
            Button { session.goBack() } label: {
                Image(systemName: "chevron.left")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .background { Circle().fill(.clear).mjrGlassDisc() }
            }
            .foregroundStyle(.primary)
            .disabled(session.selectedTab?.canGoBack != true)
            .opacity(session.selectedTab?.canGoBack == true ? 1 : 0.4)
            .onLongPressGesture {
                if session.backListItems().isEmpty {
                    session.goBack()
                } else {
                    showingBackHistory = true
                }
            }
            .transition(.scale(scale: 0.85).combined(with: .opacity).combined(with: .move(edge: .bottom)))

            addressPill
                .matchedGeometryEffect(id: "chromePill", in: pillMorphNamespace)

            Button { showingOverview = true } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "square.on.square")
                        .font(.body)
                        .frame(width: 44, height: 44)
                        .background { Circle().fill(.clear).mjrGlassDisc() }
                    Text("\(session.tabs.count)")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .mjrGlassCapsule()
                        .offset(x: 4, y: -4)
                }
            }
            .foregroundStyle(.primary)
            .transition(.scale(scale: 0.85).combined(with: .opacity).combined(with: .move(edge: .bottom)))

            Button { showingMenuSheet = true } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .background { Circle().fill(.clear).mjrGlassDisc() }
            }
            .foregroundStyle(.primary)
            .transition(.scale(scale: 0.85).combined(with: .opacity).combined(with: .move(edge: .bottom)))
            }
        }
        // ZStack berlabuh bawah: padding bawah MENGANGKAT pil — 2pt
        // artinya pil turun dekat tab bar (18pt di v1.2.10/11 keliru menaikkan).
        .padding(.horizontal, 12)
        .padding(.bottom, 2)
        .animation(.spring(response: 0.5, dampingFraction: 0.9, blendDuration: 0), value: session.chromeCollapsed)
        // Sheets + keyboard shortcuts live on the HStack (not on the
        // menu button) so they survive the collapse: unmounting the
        // button would dismiss an open sheet and drop the shortcuts.
        .sheet(isPresented: $showingMenuSheet) {
            menuSheet
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
                .presentationDetents([.height(240)])
                .presentationDragIndicator(.hidden)
        }
        .sheet(isPresented: $showingSettingsSheet) {
            SettingsView(showsDoneButton: true)
                .mjrSheetGlass()
                .scrollContentBackground(.hidden)
        }
        .background(menuKeyboardShortcuts)
        // Measure the navbar only (not the DevTools row or cards above
        // it): the bottom-bar lift only has to clear the pill, and
        // measuring the whole stack floated the page bar too high.
        .background(GeometryReader { proxy in Color.clear.preference(key: ChromeStackHeightKey.self, value: proxy.size.height).preference(key: NavBarFrameKey.self, value: proxy.frame(in: .global)) })
        // Jalur ukur utama bingkai navbar (lihat NavBarFrameReader):
        // PreferenceKey di atas tidak pernah sampai di perangkat, jadi
        // bingkai dibaca lewat callback langsung dan tiap perubahan
        // bingkai memicu penanaman geometri pil yang segar ke halaman.
        .overlay(NavBarFrameReader { frame in
            navBarFrame = frame
            refreshChromeOverlap()
        })
    }

    /// Safari-style mini pill (v1.1.6): while the chrome is collapsed
    /// the whole bottom bar shrinks to this small host-only pill.
    /// Tapping it focuses the address field with the whole URL
    /// selected, Via-style (v1.1.10) — one tap, ready to type/paste.
    private var collapsedHostPill: some View {
        Button { focusAddressBar() } label: {
            HStack(spacing: 6) {
                Image(systemName: (session.selectedTab?.urlString.hasPrefix("https://") == true) ? "lock.fill" : "globe")
                    .font(.caption2.weight(.semibold))
                Text(collapsedAddressText(for: session.selectedTab?.urlString ?? ""))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16).padding(.vertical, 11)
            .background { Capsule().fill(.clear).mjrGlassCapsule() }
        .matchedGeometryEffect(id: "chromePill", in: pillMorphNamespace)
        }
        .buttonStyle(.plain)
        .transition(.scale(scale: 0.8).combined(with: .opacity).combined(with: .move(edge: .bottom)))
    }

    /// Via-style site popup from the shield button: the site's title and
    /// URL, then the three site actions (cookies, site configuration,
    /// reader mode). Tapping anywhere outside dismisses it.
    private var siteInfoPopup: some View {
        let tab = session.selectedTab
        let title = tab?.title ?? "Situs ini"
        let urlString = tab?.urlString ?? ""
        let shareURL = (tab?.urlString).flatMap { URL(string: $0) }.flatMap { $0.scheme != nil ? $0 : nil }
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                PrivacyShieldIcon(active: store.browserSettings.adBlockEnabled || store.browserSettings.customAdBlockEnabled)
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Button { session.reload() } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(.primary)
                }
            }
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline)
                    siteURLText(urlString)
                        .font(.subheadline)
                        .lineLimit(2)
                }
                Spacer()
                if let shareURL {
                    Button { shareURLExternally(shareURL) } label: {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(.primary)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                Button("Lihat cookie") { showingSiteInfo = false; showingCookies = true }
                if !currentCleanHost.isEmpty {
                    Button("Konfigurasi situs") { showingSiteInfo = false; showingSiteConfig = true }
                }
                Button("Mode Baca") { showingSiteInfo = false; openReaderMode() }
                    .disabled(tab?.showsStartPage == true)
            }
            .font(.subheadline)
            .foregroundStyle(.blue)
        }
        .padding(16)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.2), radius: 16, y: 4)
        .padding(.horizontal, 8)
        .padding(.top, 8)
    }

    /// The popup's URL line: Via colours the https scheme green.
    private func siteURLText(_ urlString: String) -> Text {
        if urlString.hasPrefix("https://") {
            return Text("https").foregroundColor(.green) + Text(String(urlString.dropFirst(5)))
        }
        return Text(urlString)
    }

    private var currentCleanHost: String {
        BrowserSession.cleanHostEntry(session.selectedTab?.host ?? "")
    }

    private var cookieStore: WKWebsiteDataStore {
        session.webViews[session.selectedID]?.configuration.websiteDataStore ?? WKWebsiteDataStore.default()
    }

    /// Scroll/lift clearance: the real navbar height plus its bottom
    /// padding and a small gap. Until the navbar is measured, fall
    /// back to the old magic number so the first frames are sane.
    /// Assigning bottomScrollInset re-pushes the lift via its didSet.
    // v1.2.58 (hybrid "pil seolah tab bar"): ruang TETAP yang
    // dicadangkan di bawah halaman setinggi footprint pil kecil
    // (tinggi pil saat menciut + margin bawah 6pt). Web view berakhir
    // di atas zona ini di SEMUA kondisi chrome, jadi bottom:0 bar web
    // otomatis jatuh di atas pil kecil tanpa reflow saat pil
    // menciut/mengembang. Saat pil besar, chrome menimpa halaman di
    // atas zona ini dan lift script yang bekerja (sudah terbukti).
    // Tinggi pil diambil dari pengukuran bingkai saat menciut;
    // fallback 44pt sebelum pengukuran pertama.
    private var reservedBottomSpace: CGFloat {
        (collapsedChromeHeight > 0 ? collapsedChromeHeight : 44) + 6
    }

    private func refreshBottomInset() {
        // macOS (v1.1.18): no bottom chrome — the page paints to the
        // window's bottom edge like Safari; no scroll inset needed.
        if MacSupport.isMac {
            session.bottomScrollInset = 0
            return
        }
        let chrome = chromeStackHeight > 0 ? 6 + chromeStackHeight + 8 : 66
        let next = bottomSafeInset + chrome
        // v1.2.35: jangan assign kalau cuma jitter <=0,5pt — assign
        // memicu didSet → applyScrollInsets + dorongan JS ke semua
        // tab; selama animasi flip chrome (scroll), nilai ini
        // berubah tiap frame dan badainya terjadi tepat saat pengguna
        // sedang menggeser halaman. Guard yang sama sudah ada di
        // refreshChromeOverlap; di sini belum ada.
        guard abs(next - session.bottomScrollInset) > 0.5 else { return }
        session.bottomScrollInset = next
    }

    /// Real chrome overlap: how far the web viewport's bottom edge extends
    /// below the floating navbar's top edge, in the shared browser space.
    /// The lift script only needs to clear the overlap — when the viewport
    /// already ends above the pill (the usual layout, where the pill sits
    /// below the page area), the lift is zero and a site's fixed bottom
    /// bar sits at its natural bottom, just above the pill, the way
    /// Chrome shows it. Until both frames are measured, the scroll inset
    /// stays the pushed value.
    /// v1.2.52: `force` dipakai saat status pil berubah (menciut/
    /// mengembang karena scroll) — dorongan harus sampai ke halaman
    /// walau bingkai terukur tampak sama (dedupe 0,5pt), supaya setter
    /// __mjrSetChromeBottom di halaman menjatuhkan scroll-hold dan
    /// pass lift berikutnya memakai tinggi pil yang sedang berlaku.
    /// Tanpa ini, tab bar web tidak ikut turun ke atas pil kecil saat
    /// scroll dan tidak kembali ke atas pil besar saat normal: halaman
    /// hanya memakai nilai default/terakhir (probe perangkat: pillTop=0).
    private func refreshChromeOverlap(force: Bool = false) {
        // Guard bingkai webView dihapus: bingkai navbar kini datang dari
        // NavBarFrameReader (callback langsung, bukan PreferenceKey yang
        // mati di perangkat), dan batas viewport dibaca langsung dari
        // webView saat push — tidak ada lagi ketergantungan pada
        // pengiriman WebViewFrameKey.
        guard navBarFrame.height > 0 else { return }
        // The bar's natural bottom is the layout viewport's bottom edge:
        // the web view's bounds minus its bottom safe-area inset (the
        // dock zone the page never paints into). Measure the overlap
        // in the web view's own coordinates: convert the pill's window
        // frame into the web view, so no SwiftUI coordinate-space
        // mismatch can under-read the overlap (v1.0.42 read ~0 while
        // the pill covered the bar by ~15px).
        let id = session.selectedID
        if let webView = session.webViews[id], webView.window != nil {
            let pillInWebView = webView.convert(navBarFrame, from: nil)
            let viewportBottom = webView.bounds.height - webView.safeAreaInsets.bottom
            let overlap = viewportBottom - pillInWebView.minY
            let lift = max(0, overlap + 20)
            if !force {
                guard abs(lift - session.chromeLiftPx) > 0.5 || abs(pillInWebView.minY - session.pillTopPx) > 0.5 else { return }
            }
            session.chromeLiftPx = lift
            session.pillTopPx = pillInWebView.minY
            session.pushBottomBarLift(to: webView, force: force)
            return
        }
        // No window yet (tab switch / early layout): keep the last
        // measured lift. Adopting the scroll inset here would flap
        // px — it is a different height — and freeze a wrong lift
        // via the scroll hold, so push the current value unchanged.
        if let webView = session.webViews[id] {
            session.pushBottomBarLift(to: webView, force: force)
        }
    }

    /// Collapsed address-pill text, Safari-style: just the host
    /// ("m.youtube.com", "10.128.4.218:5000"), no scheme, path, query or
    /// fragment. The full URL returns as soon as the field is tapped for
    /// editing. Strings without a host (start page, about:blank) pass
    /// through unchanged so the placeholder still shows.
    private func collapsedAddressText(for urlString: String) -> String {
        guard let url = URL(string: urlString), let host = url.host, !host.isEmpty else { return urlString }
        guard let port = url.port else { return host }
        let shownHost = host.contains(":") ? "[\(host)]" : host
        return "\(shownHost):\(port)"
    }

    private var addressPill: some View {
        HStack(spacing: 8) {
            Button { showingSiteInfo.toggle() } label: {
                PrivacyShieldIcon(active: store.browserSettings.adBlockEnabled || store.browserSettings.customAdBlockEnabled)
            }
            // A load failure leaves a mark right on the URL itself, so
            // the reason is visible even after the banner is dismissed.
            if session.selectedTab?.loadErrorCode != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.footnote)
            }
            if session.pageUsesDRM {
                Button { showingForensics = true } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "lock.fill")
                        Text("DRM")
                    }
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Color.purple, in: Capsule())
                }
            }
            TextField("Cari atau masukkan alamat", text: $addressDraft, onEditingChanged: { editing in
                isEditingAddress = editing
                // Swap the text on the next runloop: changing a
                // TextField's bound text inside this callback is
                // unreliable (the field keeps showing the old text),
                // which is why tapping the host pill never revealed
                // the full URL.
                DispatchQueue.main.async {
                    if let tab = session.selectedTab {
                        addressDraft = editing ? tab.urlString : collapsedAddressText(for: tab.urlString)
                    }
                    if editing {
                        // Via-style: select the whole URL once the
                        // full address is in the field (v1.1.10).
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            UIApplication.shared.sendAction(#selector(UIResponder.selectAll(_:)), to: nil, from: nil, for: nil)
                        }
                    }
                    if !editing {
                        // The keyboard dismissal animates the safe area;
                        // re-push the lift once it has settled so the
                        // page bar drops back to the pill.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { session.applyScrollInsets() }
                    }
                }
            })
            .onTapGesture {
                // Pre-fill the full URL before focus lands, so the
                // field opens on the whole address, not the host.
                // Guarded: taps while already editing (cursor moves)
                // must never reset what the user typed.
                if !isEditingAddress, let tab = session.selectedTab {
                    addressDraft = tab.urlString
                }
            }
            .focused($addressFocused)
            .autocapitalization(.none).autocorrectionDisabled()
            .onSubmit { commitAddress() }
            .submitLabel(.go)
            if session.selectedTab?.isLoading == true {
                Button { session.stop() } label: { Image(systemName: "xmark") }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .foregroundStyle(.primary)
            } else {
                Button { session.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .foregroundStyle(.primary)
                    .onLongPressGesture {
                        // Reynard-style hard reload (long-press reload).
                        if store.browserSettings.gestureHardReload { session.hardReload() }
                    }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 3)
        .background {
            ZStack {
                Capsule().fill(.clear).mjrGlassCapsule()
                // Page-load progress lives INSIDE the pill: an accent
                // fill sweeping left to right behind the address text,
                // replacing the old 2.5pt line under the pill.
                GeometryReader { geo in
                    if let tab = session.selectedTab, tab.isLoading {
                        Capsule()
                            .fill(Color.accentColor.opacity(0.3))
                            .frame(width: max(0, geo.size.width * CGFloat(tab.progress)), height: geo.size.height)
                            .animation(.easeOut(duration: 0.2), value: tab.progress)
                    }
                }
            }
            .clipShape(Capsule())
        }
        .contextMenu {
            if let tab = session.selectedTab, let url = URL(string: tab.urlString), url.scheme != nil {
                Button { UIPasteboard.general.url = url } label: {
                    Label("Salin Link", systemImage: "link")
                }
                ShareLink(item: url) { Label("Bagikan…", systemImage: "square.and.arrow.up") }
                Button { session.newTab(url: url) } label: {
                    Label("Buka di Tab Baru", systemImage: "plus.square.on.square")
                }
            }
        }
        .onChange(of: session.selectedTab?.urlString ?? "") { newValue in
            if !isEditingAddress {
                addressDraft = collapsedAddressText(for: newValue)
            }
        }
        // Geser pill kiri/kanan = pindah tab browser (v1.2.0+1):
        // simultaneous, jadi tap/long-press di dalam pill (fokus
        // alamat, long-press reload = hard reload, tombol-tombol)
        // tetap jalan. Guard isEditingAddress: seret kursor di dalam
        // kolom alamat yang sedang diedit tidak boleh pindah tab.
        .simultaneousGesture(pillTabSwipeGesture)
    }

    /// Swipe horizontal di pill alamat: geser kiri = tab berikutnya,
    /// geser kanan = tab sebelumnya (melengkapi geser tepi WebKit yang
    /// back/forward di dalam satu tab). Threshold: >60pt dan dominan
    /// horizontal, supaya sapuan vertikal halaman dan gerakan kecil
    /// tidak ikut terpicu. Bisa dimatikan di Settings → Browser →
    /// Gestur (gesturePillTabSwipe).
    private var pillTabSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 30)
            .onEnded { value in
                guard store.browserSettings.gesturePillTabSwipe, !isEditingAddress else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > 60, abs(dx) > abs(dy) * 2 else { return }
                if dx < 0 { session.selectNextTab() } else { session.selectPreviousTab() }
            }
    }

    private func commitAddress() {
        guard let url = resolveAddressInput(addressDraft, engine: store.browserSettings.searchEngine) else { return }
        addressFocused = false
        isEditingAddress = false
        session.navigateSelected(to: url)
        addressDraft = collapsedAddressText(for: url.absoluteString)
    }

    /// One row of the address-pill suggestion list: a bookmark, a
    /// history entry, or a direct host typed by the user.
    private struct AddressSuggestion: Identifiable {
        var id: String { urlString }
        var title: String
        var urlString: String
        var isBookmark: Bool
    }

    /// Matches for what is typed in the address pill, across every
    /// site: a direct host ("github.com"), a bare host name matched
    /// against visited hosts ("github" finds github.com), then
    /// bookmarks, then history most-recent-first. Nothing is faked:
    /// every row is a real bookmark, a real visited page, or the
    /// host the user literally typed.
    private var addressSuggestions: [AddressSuggestion] {
        guard isEditingAddress else { return [] }
        let q = addressDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return [] }
        let query = q.lowercased()
        let currentURL = session.selectedTab?.urlString ?? ""
        var out: [AddressSuggestion] = []
        var seen = Set<String>()
        func append(_ title: String, _ url: String, bookmark: Bool) {
            guard url != currentURL, !seen.contains(url) else { return }
            seen.insert(url)
            out.append(AddressSuggestion(title: title, urlString: url, isBookmark: bookmark))
        }
        if !q.contains(" ") {
            if q.contains(".") {
                let lower = q.lowercased()
                let normalized = (lower.hasPrefix("http://") || lower.hasPrefix("https://")) ? q : "https://" + q
                if let url = URL(string: normalized), url.host != nil {
                    append(q, normalized, bookmark: false)
                }
            } else {
                // Bare name: "github" matches the visited host github.com.
                let candidates = store.browserSettings.bookmarks.map { ($0.title, $0.urlString) }
                    + store.browserHistory.map { ($0.title, $0.urlString) }
                for (title, url) in candidates {
                    guard let host = URL(string: url)?.host?.lowercased() else { continue }
                    let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
                    let label = bare.split(separator: ".").first.map(String.init) ?? ""
                    if label == query || label.hasPrefix(query) {
                        append(title.isEmpty ? host : title, url, bookmark: false)
                    }
                    if out.count >= 8 { break }
                }
            }
        }
        for mark in store.browserSettings.bookmarks {
            if mark.title.lowercased().contains(query) || mark.urlString.lowercased().contains(query) {
                append(mark.title, mark.urlString, bookmark: true)
            }
            if out.count >= 8 { break }
        }
        for entry in store.browserHistory.reversed() {
            if entry.title.lowercased().contains(query) || entry.urlString.lowercased().contains(query) {
                let title = entry.title.isEmpty ? (URL(string: entry.urlString)?.host ?? entry.urlString) : entry.title
                append(title, entry.urlString, bookmark: false)
            }
            if out.count >= 8 { break }
        }
        return out
    }

    private var addressSuggestionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(addressSuggestions.enumerated()), id: \.element.id) { index, suggestion in
                Button {
                    addressFocused = false
                    isEditingAddress = false
                    if let url = URL(string: suggestion.urlString) {
                        session.navigateSelected(to: url)
                        addressDraft = collapsedAddressText(for: suggestion.urlString)
                    }
                } label: {
                    HStack(spacing: 10) {
                        FaviconView(host: URL(string: suggestion.urlString)?.host ?? "", size: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(suggestion.title).font(.subheadline).lineLimit(1)
                            Text(suggestion.urlString).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: suggestion.isBookmark ? "bookmark.fill" : "clock")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                }
                .buttonStyle(.plain)
                if index < addressSuggestions.count - 1 {
                    Divider().padding(.leading, 46)
                }
            }
        }
        .background(Color.mjrSurface, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.mjrBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        .padding(.horizontal, 12)
    }


    /// www-insensitive host-list match (www.contoh.com == contoh.com,
    /// subdomains of a listed host match too).
    private func hostMatches(_ host: String, in entries: [String]) -> Bool {
        func bare(_ s: String) -> String {
            var h = BrowserSession.cleanHostEntry(s)
            if h.hasPrefix("www.") { h = String(h.dropFirst(4)) }
            return h
        }
        let h = bare(host)
        return entries.contains { e in
            let b = bare(e)
            return h == b || h.hasSuffix("." + b)
        }
    }

    /// Current zoom scale for a host (100% when the site has no entry).
    private func zoomScale(for host: String) -> Double { session.zoomScale(for: host) }

    /// Steps the site's zoom by `delta` (0.1 steps, 50%...200%) and applies
    /// it live — no page reload, via the skipNextReload flag.
    private func adjustZoom(by delta: Double) {
        guard let host = session.selectedTab?.host, !host.isEmpty else { return }
        let key = BrowserSession.cleanHostEntry(host)
        let stepped = ((zoomScale(for: host) * 10).rounded() + delta * 10) / 10
        let next = min(2.0, max(0.5, stepped))
        session.skipNextReload = true
        if next == 1.0 {
            store.browserSettings.siteZoom.removeValue(forKey: key)
        } else {
            store.browserSettings.siteZoom[key] = next
        }
        store.saveBrowserSettings()
        session.applyZoomToCurrent()
    }

    private func resetZoom() {
        guard let host = session.selectedTab?.host, !host.isEmpty else { return }
        session.skipNextReload = true
        store.browserSettings.siteZoom.removeValue(forKey: BrowserSession.cleanHostEntry(host))
        store.saveBrowserSettings()
        session.applyZoomToCurrent()
    }

    /// Per-site freeze-timer toggle: adds/removes the current host.
    /// Settings changes re-apply rules and reload via onReceive.
    private func toggleFreezeTimer(for host: String) {
        let host = BrowserSession.cleanHostEntry(host)
        var hosts = store.browserSettings.freezeTimerHosts
        if hostMatches(host, in: hosts) {
            hosts.removeAll { hostMatches($0, in: [host]) }
        } else {
            hosts.append(host)
        }
        store.browserSettings.freezeTimerHosts = hosts
        store.saveBrowserSettings()
    }

    /// Compatibility-mode toggle for the current host (DRM video sites):
    /// settings changes re-apply rules and reload via onReceive.
    private func toggleCompatMode(for host: String) {
        let host = BrowserSession.cleanHostEntry(host)
        var hosts = store.browserSettings.drmCompatHosts
        if hostMatches(host, in: hosts) {
            hosts.removeAll { hostMatches($0, in: [host]) }
        } else {
            hosts.append(host)
        }
        store.browserSettings.drmCompatHosts = hosts
        store.saveBrowserSettings()
    }

    private func openReaderMode() {
        session.fetchArticle { title, html in
            DispatchQueue.main.async {
                if html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    capturedNotice = "Mode baca tidak menemukan artikel di halaman ini."
                } else {
                    readerTitle = title
                    readerHTML = html
                    showingReader = true
                }
            }
        }
    }

    // MARK: Find in page, translate, reading list

    private var findBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Cari di halaman…", text: $findQuery)
                .focused($findFocused)
                .autocapitalization(.none).autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { runFind(backwards: false) }
            if !findQuery.isEmpty {
                Text(findCount == 0 ? "Tidak ada" : "\(findCount) hasil")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Button { findStep(backwards: true) } label: { Image(systemName: "chevron.up") }
                .foregroundStyle(.primary)
                .disabled(findQuery.isEmpty)
            Button { findStep(backwards: false) } label: { Image(systemName: "chevron.down") }
                .foregroundStyle(.primary)
                .disabled(findQuery.isEmpty)
            Button("Selesai") { closeFind() }
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .mjrGlassCard(cornerRadius: 14)
        .padding(.horizontal, 12)
        .task(id: findQuery) {
            guard !findQuery.isEmpty else { findCount = 0; return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            runFind(backwards: false)
        }
    }

    private func runFind(backwards: Bool) {
        let q = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { findCount = 0; return }
        session.countFindMatches(query: q) { n in
            DispatchQueue.main.async { findCount = n }
        }
        session.findInPage(query: q, backwards: backwards)
    }

    private func findStep(backwards: Bool) {
        let q = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        session.findInPage(query: q, backwards: backwards)
    }

    private func closeFind() {
        showingFind = false
        findQuery = ""
        findCount = 0
        session.clearFindSelection()
    }

    private func openTranslate(lang: String, name: String) {
        guard #available(iOS 26.0, *) else {
            capturedNotice = "Terjemahan Apple membutuhkan iOS 26 atau lebih baru."
            return
        }
        capturedNotice = "Menyiapkan terjemahan ke \(name)…"
        session.evaluateJS(BrowserSession.appleTranslateCollectScript()) { result, _ in
            guard let json = result as? String, json != "already",
                  let data = json.data(using: .utf8),
                  let texts = try? JSONSerialization.jsonObject(with: data) as? [String],
                  !texts.isEmpty else {
                DispatchQueue.main.async {
                    self.capturedNotice = (result as? String) == "already"
                        ? "Halaman ini sudah diterjemahkan. Muat ulang untuk kembali ke aslinya."
                        : "Tidak ada teks yang bisa diterjemahkan di halaman ini."
                }
                return
            }
            Task { @MainActor in
                if #available(iOS 26.0, *) {
                    await self.runAppleTranslation(texts: texts, lang: lang, name: name)
                }
            }
        }
    }

    @available(iOS 26.0, *)
    private func runAppleTranslation(texts: [String], lang: String, name: String) async {
        do {
            let target = Locale.Language(identifier: Self.appleLocaleIdentifier(for: lang))
            let translated = try await BrowserSession.PageTranslator().translate(texts: texts, to: target)
            guard let payload = try? JSONSerialization.data(withJSONObject: translated, options: []),
                  let payloadString = String(data: payload, encoding: .utf8) else { return }
            session.evaluateJS("window.__mjrApplyTranslations && window.__mjrApplyTranslations(\(payloadString))") { _, _ in
                Task { @MainActor in
                    self.translatedTab = self.session.selectedID
                    self.capturedNotice = "Halaman diterjemahkan ke \(name). Muat ulang untuk kembali ke aslinya."
                }
            }
        } catch {
            await MainActor.run {
                if error is BrowserSession.PageTranslator.Failure {
                    self.capturedNotice = "Bahasa halaman tidak terdeteksi, terjemahan tidak bisa dimulai."
                } else {
                    self.capturedNotice = "Terjemahan gagal disiapkan (model bahasa mungkin belum terunduh — coba lagi saat online)."
                }
            }
        }
    }

    /// BCP 47 identifiers for Apple's Translation framework: the sheet
    /// uses zh-CN/zh-TW, the framework wants zh-Hans/zh-Hant.
    private static func appleLocaleIdentifier(for code: String) -> String {
        switch code {
        case "zh-CN": return "zh-Hans"
        case "zh-TW": return "zh-Hant"
        default: return code
        }
    }

    private func showOriginalPage() {
        translatedTab = nil
        session.reload()
    }

    private func addCurrentToReadingList() {
        guard let tab = session.selectedTab, !tab.urlString.isEmpty,
              let url = URL(string: tab.urlString), url.scheme != nil else { return }
        let added = store.addReadingList(title: tab.displayTitle, urlString: tab.urlString)
        capturedNotice = added ? "Ditambahkan ke daftar bacaan." : "Sudah ada di daftar bacaan."
    }

    private func enterPictureInPicture() {
        session.evaluateJS(BrowserSession.pipScript) { result, _ in
            DispatchQueue.main.async {
                guard let str = result as? String,
                      let data = str.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    capturedNotice = "PiP: tidak ada respons dari halaman."
                    return
                }
                let status = json["status"] as? String ?? "unknown"
                switch status {
                case "none":
                    capturedNotice = "Tidak ada video di halaman ini."
                case "pip":
                    capturedNotice = "Picture in Picture aktif."
                case "pip-playing":
                    capturedNotice = "Memutar video + Picture in Picture…"
                case "unsupported":
                    let hasFn = (json["hasFn"] as? Bool) ?? false
                    var supportsText = "-"
                    if let b = json["supports"] as? Bool { supportsText = b ? "ya" : "tidak" }
                    let paused = (json["paused"] as? Bool) ?? false
                    let videos = json["videos"] as? Int ?? 0
                    let modes = (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []).joined(separator: ",")
                    capturedNotice = "PiP gagal (video: \(videos), webkit: \(hasFn ? "ya" : "tidak"), support: \(supportsText), paused: \(paused ? "ya" : "tidak"), mode: \(modes.isEmpty ? "tidak ada" : modes))."
                default:
                    capturedNotice = "PiP: status tidak dikenal."
                }
            }
        }
    }

    private func addCurrentToBookmarks() {
        guard let tab = session.selectedTab,
              let url = URL(string: tab.urlString), url.scheme != nil else {
            capturedNotice = "Buka halaman dulu sebelum menambah favorit."
            return
        }
        guard !store.browserSettings.bookmarks.contains(where: { $0.urlString == tab.urlString }) else {
            capturedNotice = "Sudah ada di favorit."
            return
        }
        store.browserSettings.bookmarks.append(BrowserBookmark(title: tab.displayTitle, urlString: tab.urlString))
        store.saveBrowserSettings()
        capturedNotice = "Ditambah ke favorit."
    }

    // MARK: - Saved logins (password manager cards + autofill)

    /// Card offering to save (or update) the login just submitted.
    private func saveLoginCard(_ prompt: SaveLoginPrompt) -> some View {
        let isUpdate = store.passwords.logins.contains { $0.host == prompt.host && $0.username == prompt.username }
        return VStack(alignment: .leading, spacing: 6) {
            Text(isUpdate ? "Perbarui kata sandi?" : "Simpan kata sandi?")
                .font(.subheadline.weight(.semibold))
            Text("\(prompt.username.isEmpty ? "(tanpa nama pengguna)" : prompt.username) • \(prompt.host)")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Simpan") {
                    store.passwords.save(host: prompt.host, username: prompt.username, password: prompt.password)
                    session.pendingSavePrompt = nil
                    capturedNotice = "Kata sandi tersimpan."
                }
                .buttonStyle(.borderedProminent)
                Button("Jangan") {
                    session.declinedSaveKeys.insert(PasswordStore.declinedKey(host: prompt.host, username: prompt.username, password: prompt.password))
                    session.pendingSavePrompt = nil
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mjrGlassCard(cornerRadius: 14)
        .padding(.horizontal, 12)
    }

    /// Card offering to fill a saved login for this page. Filling always
    /// requires Face ID / the device passcode first.
    private func autofillCard(_ offer: AutofillOffer) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "key.fill").foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Login tersimpan untuk \(offer.host)").font(.subheadline.weight(.semibold))
                Text("Isi otomatis memerlukan Face ID.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Isi") { requestAutofill(offer) }
                .buttonStyle(.borderedProminent)
            Button {
                session.autofillOffer = nil
                session.autofillSilenced = true
            } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain)
        }
        .padding(12)
        .mjrGlassCard(cornerRadius: 14)
        .padding(.horizontal, 12)
    }

    /// Card shown over the address pill when the page failed to
    /// load (DNS block, dead host, no connection, bad certificate):
    /// the reason, in the app's language, plus reload and dismiss.
    /// It stays until the next successful load, a new navigation,
    /// or the user dismisses it — a 3-second toast would vanish
    /// before anyone could read why the page is blank.
    /// Load-failure sheet (Opsi D, chosen 2026-12-01): a bottom
    /// sheet over a dimmed page — grabber, warning mark, the
    /// plain-language reason, the address and error code, a
    /// full-width reload, and copy-address + dismiss. It replaces
    /// the old floating banner; the HTTP-status surface is the
    /// Opsi F top card (httpErrorView).
    private func loadErrorSheet(tab: BrowserTabState, code: Int) -> some View {
        let language = store.settings.language
        let labels = errorUILabels(language: language)
        let address = tab.host.isEmpty ? tab.urlString : tab.host
        return VStack(spacing: 14) {
            Capsule()
                .fill(Color.secondary.opacity(0.35))
                .frame(width: 36, height: 5)
            ZStack {
                Circle()
                    .fill(Color.orange.opacity(0.15))
                    .frame(width: 56, height: 56)
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
            }
            Text(labels.bannerTitle)
                .font(.headline.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(loadErrorMessage(code: code, language: language))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                HStack {
                    Text(labels.addressLabel)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(address)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.vertical, 8)
                Divider()
                HStack {
                    Text(labels.errorCodeLabel)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(code)")
                        .monospacedDigit()
                }
                .padding(.vertical, 8)
            }
            .font(.subheadline)
            Button { session.reload() } label: {
                Text(labels.reload)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            HStack(spacing: 12) {
                Button { UIPasteboard.general.string = tab.urlString.isEmpty ? tab.host : tab.urlString } label: {
                    Text(labels.copyAddress)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button { session.clearLoadError(for: tab.id) } label: {
                    Text(labels.dismiss)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(20)
        .mjrGlassCard(cornerRadius: 24)
        .shadow(color: .black.opacity(0.15), radius: 20, y: 8)
        .padding(.horizontal, 12)
    }

    /// Button labels and the banner title for the error screens, in
    /// the language selected in Settings. Unknown language codes
    /// fall back to English — the same fallback the string catalog
    /// gives the rest of the UI.
    private func errorUILabels(language: String) -> (reload: String, dismiss: String, back: String, original: String, bannerTitle: String, copyAddress: String, addressLabel: String, errorCodeLabel: String) {
        let table: [String: (String, String, String, String, String, String, String, String)] = [
            "id": ("Muat Ulang", "Tutup", "Kembali", "Lihat halaman asli", "Halaman tidak dapat dibuka", "Salin alamat", "Alamat", "Kode error"),
            "ar": ("إعادة تحميل", "إغلاق", "رجوع", "عرض الصفحة الأصلية", "تعذّر فتح هذه الصفحة", "نسخ العنوان", "العنوان", "رمز الخطأ"),
            "fr": ("Recharger", "Fermer", "Retour", "Voir la page d'origine", "Cette page n'a pas pu s'ouvrir", "Copier l'adresse", "Adresse", "Code d'erreur"),
            "de": ("Neu laden", "Schließen", "Zurück", "Originalseite anzeigen", "Diese Seite konnte nicht geöffnet werden", "Adresse kopieren", "Adresse", "Fehlercode"),
            "ja": ("再読み込み", "閉じる", "戻る", "元のページを表示", "このページを開けませんでした", "アドレスをコピー", "アドレス", "エラーコード"),
        ]
        let t = table[language] ?? ("Reload", "Dismiss", "Back", "View original page", "This page couldn't be opened", "Copy address", "Address", "Error code")
        return (t.0, t.1, t.2, t.3, t.4, t.5, t.6, t.7)
    }

    /// Plain-language reason for a load failure, in the language
    /// selected in Settings. The DNS wording stays hedged in every
    /// language: the app cannot prove a DNS filter blocked the host.
    private func loadErrorMessage(code: Int, language: String) -> String {
        let category: String
        switch code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            category = "host"
        case NSURLErrorCannotConnectToHost:
            category = "connect"
        case NSURLErrorNotConnectedToInternet:
            category = "offline"
        case NSURLErrorTimedOut:
            category = "timeout"
        case -1200, -1201, -1202, -1203, -1204, -1205, -1206:
            category = "ssl"
        default:
            category = "default"
        }
        let table: [String: [String: String]] = [
            "id": [
                "host": "Host tidak ditemukan. Alamatnya mungkin salah eja, atau DNS yang aktif (mis. AdGuard) memblokir alamat ini. Coba matikan DNS/AdGuard, lalu muat ulang.",
                "connect": "Tidak dapat terhubung ke server. Server tidak menjawab, atau DNS yang aktif (mis. AdGuard) menghalangi alamat ini. Coba matikan DNS/AdGuard, lalu muat ulang.",
                "offline": "Tidak ada koneksi internet. Periksa Wi-Fi atau data seluler, lalu muat ulang.",
                "timeout": "Waktu memuat habis. Server lambat atau tidak merespons — coba muat ulang.",
                "ssl": "Koneksi tidak aman: sertifikat situs tidak dapat diverifikasi. Periksa tanggal dan waktu perangkat, atau coba jaringan lain (DNS/proxy bisa ikut campur).",
                "default": "Halaman gagal dimuat. Periksa alamat dan koneksi, lalu coba muat ulang.",
            ],
            "ar": [
                "host": "تعذّر العثور على المضيف. قد يكون العنوان مكتوبًا بشكل خاطئ، أو أن DNS النشط (مثل AdGuard) يحظر هذا العنوان. جرّب إيقاف DNS/AdGuard ثم أعد التحميل.",
                "connect": "تعذّر الاتصال بالخادم. الخادم لا يستجيب، أو أن DNS النشط (مثل AdGuard) يحظر هذا العنوان. جرّب إيقاف DNS/AdGuard ثم أعد التحميل.",
                "offline": "لا يوجد اتصال بالإنترنت. تحقق من Wi-Fi أو بيانات الجوال ثم أعد التحميل.",
                "timeout": "انتهت مهلة التحميل. الخادم بطيء أو لا يستجيب — جرّب إعادة التحميل.",
                "ssl": "الاتصال غير آمن: تعذّر التحقق من شهادة الموقع. تحقق من تاريخ الجهاز ووقته، أو جرّب شبكة أخرى (قد يتدخل DNS/الوكيل).",
                "default": "تعذّر تحميل الصفحة. تحقق من العنوان والاتصال ثم جرّب إعادة التحميل.",
            ],
            "fr": [
                "host": "Hôte introuvable. L'adresse est peut-être mal orthographiée, ou le DNS actif (ex. AdGuard) bloque cette adresse. Essayez de désactiver DNS/AdGuard, puis rechargez.",
                "connect": "Impossible de se connecter au serveur. Le serveur ne répond pas, ou le DNS actif (ex. AdGuard) bloque cette adresse. Essayez de désactiver DNS/AdGuard, puis rechargez.",
                "offline": "Pas de connexion Internet. Vérifiez le Wi-Fi ou les données mobiles, puis rechargez.",
                "timeout": "Délai de chargement dépassé. Le serveur est lent ou ne répond pas — essayez de recharger.",
                "ssl": "Connexion non sécurisée : le certificat du site n'a pas pu être vérifié. Vérifiez la date et l'heure de l'appareil, ou essayez un autre réseau (DNS/proxy peut interférer).",
                "default": "La page n'a pas pu se charger. Vérifiez l'adresse et votre connexion, puis réessayez.",
            ],
            "de": [
                "host": "Host nicht gefunden. Die Adresse ist möglicherweise falsch geschrieben, oder das aktive DNS (z. B. AdGuard) blockiert diese Adresse. Versuche, DNS/AdGuard auszuschalten und dann neu zu laden.",
                "connect": "Verbindung zum Server nicht möglich. Der Server antwortet nicht, oder das aktive DNS (z. B. AdGuard) blockiert diese Adresse. Versuche, DNS/AdGuard auszuschalten und dann neu zu laden.",
                "offline": "Keine Internetverbindung. Prüfe WLAN oder mobile Daten und lade dann neu.",
                "timeout": "Laden hat zu lange gedauert. Der Server ist langsam oder antwortet nicht — versuche, neu zu laden.",
                "ssl": "Verbindung nicht sicher: Das Zertifikat der Website konnte nicht überprüft werden. Prüfe Datum und Uhrzeit des Geräts oder versuche ein anderes Netzwerk (DNS/Proxy kann stören).",
                "default": "Die Seite konnte nicht geladen werden. Prüfe Adresse und Verbindung und versuche es dann erneut.",
            ],
            "ja": [
                "host": "ホストが見つかりません。アドレスの綴りが間違っているか、有効なDNS（AdGuardなど）がこのアドレスをブロックしている可能性があります。DNS/AdGuardをオフにしてから再読み込みしてみてください。",
                "connect": "サーバーに接続できません。サーバーが応答しないか、有効なDNS（AdGuardなど）がこのアドレスをブロックしています。DNS/AdGuardをオフにしてから再読み込みしてみてください。",
                "offline": "インターネットに接続していません。Wi-Fiまたはモバイルデータを確認してから再読み込みしてください。",
                "timeout": "読み込みがタイムアウトしました。サーバーが遅いか応答していません — 再読み込みしてみてください。",
                "ssl": "接続が安全ではありません。サイトの証明書を確認できませんでした。デバイスの日付と時刻を確認するか、別のネットワークを試してください（DNS/プロキシが影響する場合があります）。",
                "default": "ページを読み込めませんでした。アドレスと接続を確認してから、もう一度試してください。",
            ],
            "en": [
                "host": "Host not found. The address may be misspelled, or the active DNS (e.g. AdGuard) may be blocking this address. Try turning off DNS/AdGuard, then reload.",
                "connect": "Couldn't connect to the server. The server isn't responding, or the active DNS (e.g. AdGuard) is blocking this address. Try turning off DNS/AdGuard, then reload.",
                "offline": "No internet connection. Check Wi-Fi or mobile data, then reload.",
                "timeout": "Loading timed out. The server is slow or not responding — try reloading.",
                "ssl": "Connection not secure: the site's certificate couldn't be verified. Check the device date and time, or try another network (DNS/proxy can interfere).",
                "default": "The page failed to load. Check the address and your connection, then try reloading.",
            ],
        ]
        return table[language]?[category] ?? table["en"]![category]!
    }

    /// The app's own error card for HTTP error statuses (Opsi F,
    /// chosen 2026-12-01): a card pinned near the top — the big
    /// status code beside the title and message, reload + back
    /// inside the card — over the server's own page, dimmed. The
    /// chrome stays usable, and tapping the dimmed page (or "Lihat
    /// halaman asli") reveals the server's page for the current
    /// load. Reloading re-checks the status and brings the card
    /// back if the error persists. Applies to every HTTP error
    /// status; only the title/message data changes per code.
    private func httpErrorView(tab: BrowserTabState, code: Int) -> some View {
        let language = store.settings.language
        let labels = errorUILabels(language: language)
        let info = httpErrorInfo(for: code, language: language)
        return ZStack(alignment: .top) {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture { session.clearHTTPError(for: tab.id) }
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 16) {
                        Text("\(code)")
                            .font(.system(size: 52, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.mjrAccent)
                            .monospacedDigit()
                        VStack(alignment: .leading, spacing: 4) {
                            Text(info.title)
                                .font(.headline.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            Text(info.message)
                                .font(.subheadline)
                                .foregroundStyle(Color.mjrMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    HStack(spacing: 12) {
                        Button { session.reload() } label: {
                            Label(labels.reload, systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        if tab.canGoBack {
                            Button { session.goBack() } label: {
                                Label(labels.back, systemImage: "chevron.left")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    Button(labels.original) { session.clearHTTPError(for: tab.id) }
                        .font(.subheadline)
                        .foregroundStyle(Color.mjrAccent)
                        .frame(maxWidth: .infinity)
                }
                .padding(20)
                .mjrGlassCard(cornerRadius: 20)
                .shadow(color: .black.opacity(0.15), radius: 20, y: 8)
                .frame(maxWidth: 560)
                .padding(.horizontal, 12)
                .padding(.top, 12)
                Spacer()
            }
        }
    }

    /// Title, message and icon for an HTTP error status, in the
    /// language selected in Settings (id/en/ar/fr/de/ja — the
    /// languages in the picker; anything else falls back to English).
    private func httpErrorInfo(for code: Int, language: String) -> (title: String, message: String, icon: String) {
        let table: [String: [Int: (String, String)]] = [
            "id": [
                400: ("Permintaan buruk", "Server tidak memahami permintaan ini. Coba periksa alamatnya, lalu muat ulang."),
                401: ("Perlu masuk dulu", "Halaman ini memerlukan login. Masuk dulu di situsnya, lalu coba lagi."),
                403: ("Akses ditolak", "Server menolak permintaan ini. Halaman ini mungkin butuh izin khusus atau diblokir untuk lokasimu."),
                404: ("Halaman tidak ditemukan", "Alamat ini tidak ada di server — mungkin sudah dipindah, diganti nama, atau dihapus. Periksa ejaan alamatnya."),
                405: ("Metode tidak diizinkan", "Alamat ini tidak menerima cara akses ini. Biasanya terjadi pada tautan atau formulir yang sudah kedaluwarsa."),
                408: ("Server kehabisan waktu", "Server terlalu lama merespons. Periksa koneksimu, lalu muat ulang."),
                410: ("Halaman sudah dihapus", "Halaman ini sudah dihapus permanen dari server dan tidak akan kembali."),
                429: ("Terlalu banyak permintaan", "Kamu mengirim terlalu banyak permintaan dalam waktu singkat. Tunggu sebentar, lalu muat ulang."),
                500: ("Server bermasalah", "Ini masalah di sisi server, bukan di HP-mu. Coba muat ulang sebentar lagi."),
                502: ("Gateway buruk", "Server perantara gagal mendapatkan jawaban dari server aslinya. Coba muat ulang sebentar lagi."),
                503: ("Layanan tidak tersedia", "Server sedang perawatan atau kewalahan. Coba lagi sebentar lagi."),
                504: ("Gateway kehabisan waktu", "Server perantara menunggu terlalu lama. Coba muat ulang sebentar lagi."),
            ],
            "ar": [
                400: ("طلب غير صالح", "لم يفهم الخادم هذا الطلب. تحقق من العنوان ثم أعد التحميل."),
                401: ("يلزم تسجيل الدخول", "تتطلب هذه الصفحة تسجيل الدخول. سجّل الدخول في الموقع أولًا ثم حاول مجددًا."),
                403: ("تم رفض الوصول", "رفض الخادم هذا الطلب. قد تحتاج هذه الصفحة إلى إذن خاص أو تكون محظورة في موقعك."),
                404: ("الصفحة غير موجودة", "هذا العنوان غير موجود على الخادم — ربما نُقل أو أعيدت تسميته أو حُذف. تحقق من كتابة العنوان."),
                405: ("الطريقة غير مسموح بها", "هذا العنوان لا يقبل طريقة الوصول هذه. يحدث هذا عادة مع روابط أو نماذج منتهية الصلاحية."),
                408: ("انتهت مهلة الخادم", "استغرق الخادم وقتًا طويلًا للرد. تحقق من اتصالك ثم أعد التحميل."),
                410: ("تمت إزالة الصفحة", "أُزيلت هذه الصفحة نهائيًا من الخادم ولن تعود."),
                429: ("طلبات كثيرة جدًا", "أرسلت طلبات كثيرة جدًا في وقت قصير. انتظر قليلًا ثم أعد التحميل."),
                500: ("خطأ في الخادم", "هذه مشكلة من جهة الخادم وليست من هاتفك. جرّب إعادة التحميل بعد قليل."),
                502: ("بوابة سيئة", "فشل الخادم الوسيط في الحصول على إجابة من الخادم الأصلي. جرّب إعادة التحميل بعد قليل."),
                503: ("الخدمة غير متوفرة", "الخادم قيد الصيانة أو مثقل بالطلبات. حاول مجددًا بعد قليل."),
                504: ("انتهت مهلة البوابة", "انتظر الخادم الوسيط وقتًا طويلًا جدًا. جرّب إعادة التحميل."),
            ],
            "fr": [
                400: ("Requête incorrecte", "Le serveur n'a pas compris cette requête. Vérifiez l'adresse, puis rechargez."),
                401: ("Connexion requise", "Cette page exige une connexion. Connectez-vous d'abord sur le site, puis réessayez."),
                403: ("Accès refusé", "Le serveur a refusé cette requête. Cette page nécessite peut-être une autorisation spéciale ou est bloquée pour votre région."),
                404: ("Page introuvable", "Cette adresse n'existe pas sur le serveur — elle a peut-être été déplacée, renommée ou supprimée. Vérifiez l'orthographe de l'adresse."),
                405: ("Méthode non autorisée", "Cette adresse n'accepte pas ce type d'accès. Cela arrive en général avec des liens ou des formulaires expirés."),
                408: ("Le serveur a expiré", "Le serveur a mis trop de temps à répondre. Vérifiez votre connexion, puis rechargez."),
                410: ("Page supprimée", "Cette page a été définitivement supprimée du serveur et ne reviendra pas."),
                429: ("Trop de requêtes", "Vous avez envoyé trop de requêtes en peu de temps. Attendez un moment, puis rechargez."),
                500: ("Erreur du serveur", "C'est un problème côté serveur, pas de votre téléphone. Réessayez dans un moment."),
                502: ("Mauvaise passerelle", "Le serveur proxy n'a pas obtenu de réponse du serveur d'origine. Réessayez dans un moment."),
                503: ("Service indisponible", "Le serveur est en maintenance ou surchargé. Réessayez dans un moment."),
                504: ("Délai de passerelle dépassé", "Le serveur proxy a attendu trop longtemps. Essayez de recharger."),
            ],
            "de": [
                400: ("Ungültige Anfrage", "Der Server hat diese Anfrage nicht verstanden. Prüfe die Adresse und lade dann neu."),
                401: ("Anmeldung erforderlich", "Diese Seite erfordert eine Anmeldung. Melde dich zuerst auf der Website an und versuche es dann erneut."),
                403: ("Zugriff verweigert", "Der Server hat diese Anfrage abgelehnt. Diese Seite benötigt möglicherweise eine besondere Berechtigung oder ist für deinen Standort gesperrt."),
                404: ("Seite nicht gefunden", "Diese Adresse existiert nicht auf dem Server — sie wurde möglicherweise verschoben, umbenannt oder gelöscht. Prüfe die Schreibweise der Adresse."),
                405: ("Methode nicht erlaubt", "Diese Adresse akzeptiert diese Art des Zugriffs nicht. Das passiert meist bei abgelaufenen Links oder Formularen."),
                408: ("Server-Zeitüberschreitung", "Der Server hat zu lange für eine Antwort gebraucht. Prüfe deine Verbindung und lade dann neu."),
                410: ("Seite entfernt", "Diese Seite wurde endgültig vom Server entfernt und kommt nicht zurück."),
                429: ("Zu viele Anfragen", "Du hast in kurzer Zeit zu viele Anfragen gesendet. Warte einen Moment und lade dann neu."),
                500: ("Serverfehler", "Das ist ein Problem auf Serverseite, nicht an deinem Telefon. Versuche es in Kürze erneut."),
                502: ("Fehlerhaftes Gateway", "Der Proxy-Server hat keine Antwort vom Ursprungsserver erhalten. Versuche es in Kürze erneut."),
                503: ("Dienst nicht verfügbar", "Der Server wird gewartet oder ist überlastet. Versuche es in Kürze erneut."),
                504: ("Gateway-Zeitüberschreitung", "Der Proxy-Server hat zu lange gewartet. Versuche, neu zu laden."),
            ],
            "ja": [
                400: ("不正なリクエスト", "サーバーがこのリクエストを理解できませんでした。アドレスを確認してから再読み込みしてください。"),
                401: ("ログインが必要です", "このページにはログインが必要です。まずサイトにログインしてから、もう一度お試しください。"),
                403: ("アクセスが拒否されました", "サーバーがこのリクエストを拒否しました。このページには特別な権限が必要か、お住まいの地域でブロックされている可能性があります。"),
                404: ("ページが見つかりません", "このアドレスはサーバーに存在しません — 移動・名前変更・削除された可能性があります。アドレスの綴りを確認してください。"),
                405: ("メソッドは許可されていません", "このアドレスはこの種のアクセスを受け付けません。通常、期限切れのリンクやフォームで発生します。"),
                408: ("サーバーがタイムアウトしました", "サーバーの応答に時間がかかりすぎました。接続を確認してから再読み込みしてください。"),
                410: ("ページは削除されました", "このページはサーバーから完全に削除され、戻ってきません。"),
                429: ("リクエストが多すぎます", "短時間にリクエストを送りすぎました。少し待ってから再読み込みしてください。"),
                500: ("サーバーエラー", "これはお使いの端末ではなくサーバー側の問題です。しばらくしてから再読み込みしてみてください。"),
                502: ("不正なゲートウェイ", "プロキシサーバーが元のサーバーから回答を得られませんでした。しばらくしてから再読み込みしてみてください。"),
                503: ("サービスを利用できません", "サーバーはメンテナンス中か過負荷状態です。しばらくしてからもう一度お試しください。"),
                504: ("ゲートウェイがタイムアウトしました", "プロキシサーバーの待機時間が長すぎました。再読み込みしてみてください。"),
            ],
            "en": [
                400: ("Bad request", "The server didn't understand this request. Check the address, then reload."),
                401: ("Sign-in required", "This page requires you to sign in. Sign in on the site first, then try again."),
                403: ("Access denied", "The server refused this request. This page may need special permission or be blocked for your location."),
                404: ("Page not found", "This address doesn't exist on the server — it may have been moved, renamed, or deleted. Check the spelling of the address."),
                405: ("Method not allowed", "This address doesn't accept this kind of access. This usually happens with expired links or forms."),
                408: ("Server timed out", "The server took too long to respond. Check your connection, then reload."),
                410: ("Page removed", "This page has been permanently removed from the server and won't be back."),
                429: ("Too many requests", "You sent too many requests in a short time. Wait a moment, then reload."),
                500: ("Server error", "This is a problem on the server's side, not your phone. Try reloading in a bit."),
                502: ("Bad gateway", "The proxy server failed to get an answer from the origin server. Try reloading in a bit."),
                503: ("Service unavailable", "The server is under maintenance or overloaded. Try again in a bit."),
                504: ("Gateway timed out", "The proxy server waited too long. Try reloading in a bit."),
            ],
        ]
        let texts = table[language] ?? table["en"]!
        if let pair = texts[code] {
            return (pair.0, pair.1, httpErrorIcon(for: code))
        }
        if code >= 500 {
            switch language {
            case "id": return ("Server bermasalah", "Server mengembalikan kode galat \(code). Coba muat ulang sebentar lagi.", "server.rack")
            case "ar": return ("خطأ في الخادم", "أعاد الخادم رمز الخطأ \(code). جرّب إعادة التحميل بعد قليل.", "server.rack")
            case "fr": return ("Erreur du serveur", "Le serveur a renvoyé le code d'erreur \(code). Réessayez dans un moment.", "server.rack")
            case "de": return ("Serverfehler", "Der Server hat den Fehlercode \(code) zurückgegeben. Versuche es in Kürze erneut.", "server.rack")
            case "ja": return ("サーバーエラー", "サーバーがエラーコード \(code) を返しました。しばらくしてから再読み込みしてみてください。", "server.rack")
            default: return ("Server error", "The server returned error code \(code). Try reloading in a bit.", "server.rack")
            }
        }
        switch language {
        case "id": return ("Halaman tidak dapat ditampilkan", "Server mengembalikan kode galat \(code). Periksa alamatnya, lalu coba lagi.", "exclamationmark.triangle.fill")
        case "ar": return ("تعذّر عرض الصفحة", "أعاد الخادم رمز الخطأ \(code). تحقق من العنوان ثم حاول مجددًا.", "exclamationmark.triangle.fill")
        case "fr": return ("La page ne peut pas s'afficher", "Le serveur a renvoyé le code d'erreur \(code). Vérifiez l'adresse, puis réessayez.", "exclamationmark.triangle.fill")
        case "de": return ("Seite kann nicht angezeigt werden", "Der Server hat den Fehlercode \(code) zurückgegeben. Prüfe die Adresse und versuche es dann erneut.", "exclamationmark.triangle.fill")
        case "ja": return ("ページを表示できません", "サーバーがエラーコード \(code) を返しました。アドレスを確認してから、もう一度お試しください。", "exclamationmark.triangle.fill")
        default: return ("Page can't be shown", "The server returned error code \(code). Check the address, then try again.", "exclamationmark.triangle.fill")
        }
    }

    private func httpErrorIcon(for code: Int) -> String {
        switch code {
        case 400: return "exclamationmark.circle.fill"
        case 401: return "key.fill"
        case 403: return "lock.fill"
        case 404: return "magnifyingglass"
        case 405: return "slash.circle.fill"
        case 408, 504: return "clock.fill"
        case 410: return "trash.fill"
        case 429: return "hourglass"
        case 503: return "wrench.and.screwdriver"
        case 500, 502: return "server.rack"
        default: return code >= 500 ? "server.rack" : "exclamationmark.triangle.fill"
        }
    }

    private func requestAutofill(_ offer: AutofillOffer) {
        if offer.logins.count == 1 {
            let login = offer.logins[0]
            Task {
                guard await BiometricAuth.authenticate(reason: "Isi login tersimpan untuk \(offer.host)") else { return }
                fillLogin(login)
            }
        } else {
            showingAutofillPicker = true
        }
    }

    private func fillLogin(_ login: SavedLogin) {
        session.autofillOffer = nil
        session.autofillSilenced = true
        guard let password = store.passwords.password(for: login),
              let webView = session.webViews[session.selectedID] else { return }
        webView.evaluateJavaScript(PasswordStore.fillScript(username: login.username, password: password)) { result, _ in
            DispatchQueue.main.async {
                capturedNotice = (result as? Bool) == true ? "Login terisi." : "Kolom login tidak ditemukan di halaman ini."
            }
        }
    }

    private func openAI() {
        session.extractPageText { text in
            aiContext = (
                title: session.selectedTab?.displayTitle ?? "",
                url: session.selectedTab?.urlString ?? "",
                text: String(text.prefix(6000))
            )
            showingAI = true
        }
    }
}

// MARK: - Start page (search + favorites + privacy, like Safari/Chrome new tab)

/// The app's privacy mark, exactly the user's mockup: a shield
/// half-filled in blue and half white, nothing else. Used in the
/// address pill, the shield popup, and the start-page privacy card.
private struct PrivacyShieldIcon: View {
    var active: Bool

    var body: some View {
        Image(systemName: active ? "shield.lefthalf.filled" : "shield")
            .foregroundStyle(Color.mjrAccent)
    }
}

struct StartPageView: View {
    @EnvironmentObject var store: DownloadStore
    @ObservedObject var session: BrowserSession
    var onOpenShield: () -> Void
    @State private var query = ""
    @State private var showingAddBookmark = false
    @FocusState private var searchFocused: Bool
    @State private var editingFavorites = false
    @State private var showingAllFavorites = false
    @State private var showingVoiceSearch = false

    /// Favorit yang tampil di grid: 8 pertama (2 baris) kalau
    /// menciut, semua kalau "Lihat Semua" diketuk.
    private var visibleFavorites: [BrowserBookmark] {
        showingAllFavorites ? store.browserSettings.bookmarks : Array(store.browserSettings.bookmarks.prefix(8))
    }
    private var favoritesCanExpand: Bool { store.browserSettings.bookmarks.count > 8 }
    @State private var showingQRScanner = false
    @State private var showingPrivacyReport = false
    @State private var showingCustomizeStartPage = false

    /// Ukuran kartu favorit Start Page (v1.1.19 mock): di Mac
    /// kartunya lebih kecil dan tembus pandang (material), 6 kolom;
    /// iPhone tetap 72pt / 4 kolom seperti sekarang.
    private var favoriteTileSize: CGFloat { MacSupport.isMac ? 56 : 72 }
    private var favoriteIconSize: CGFloat { MacSupport.isMac ? 40 : 54 }
    private var favoriteIconPadding: CGFloat { MacSupport.isMac ? 6 : 9 }
    private var favoriteColumnCount: Int { MacSupport.isMac ? 6 : 4 }

    /// Seksi Favorit halaman awal (grid + tombol Lihat Semua /
    /// Lebih Sedikit v1.0.33), dipindah utuh dari body.
    private var favoritesSection: some View {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Situs Favorit").font(.title3.weight(.semibold))
                        Spacer()
                        Button(editingFavorites ? "Selesai" : "Edit") { editingFavorites.toggle() }
                            .foregroundStyle(Color.mjrAccent)
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: favoriteColumnCount), spacing: 14) {
                        ForEach(visibleFavorites) { mark in
                            Button {
                                if !editingFavorites, let url = URL(string: mark.urlString) { session.navigateSelected(to: url) }
                            } label: {
                                VStack(spacing: 6) {
                                    ZStack(alignment: .topTrailing) {
                                        FaviconView(host: URL(string: mark.urlString)?.host ?? "", size: favoriteIconSize)
                                            .padding(favoriteIconPadding)
                                            .frame(width: favoriteTileSize, height: favoriteTileSize)
                                            .mjrGlassCard(cornerRadius: 18)
                                            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.mjrBorder, lineWidth: 1))
                                        if editingFavorites {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.body)
                                                .foregroundStyle(.red)
                                                .background(Color.mjrSurface, in: Circle())
                                                .offset(x: 7, y: -7)
                                                .highPriorityGesture(TapGesture().onEnded {
                                                    store.browserSettings.bookmarks.removeAll { $0.id == mark.id }
                                                    store.saveBrowserSettings()
                                                })
                                        }
                                    }
                                    Text(mark.title).font(.subheadline).lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    store.browserSettings.bookmarks.removeAll { $0.id == mark.id }
                                    store.saveBrowserSettings()
                                } label: { Label("Hapus favorit", systemImage: "trash") }
                            }
                        }
                        Button { showingAddBookmark = true } label: {
                            VStack(spacing: 6) {
                                Image(systemName: "plus")
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(Color.mjrAccent)
                                    .frame(width: favoriteTileSize, height: favoriteTileSize)
                                    .background(Color.mjrAccent.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
                                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.mjrAccent.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
                                Text("Tambah").font(.subheadline)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    if favoritesCanExpand {
                        Button(showingAllFavorites ? "Lebih Sedikit" : "Lihat Semua (\(store.browserSettings.bookmarks.count))") {
                            showingAllFavorites.toggle()
                        }
                        .font(.subheadline)
                        .foregroundStyle(Color.mjrAccent)
                        .frame(maxWidth: .infinity)
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
    }

    private var adBlockOn: Bool {
        store.browserSettings.adBlockEnabled || store.browserSettings.customAdBlockEnabled
    }
    private var distinctHostsLast7Days: Int {
        let cutoff = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? .distantPast
        return Set(store.browserHistory.filter { $0.date >= cutoff }.compactMap { mjrHost($0.urlString) }).count
    }

    /// Kartu Laporan Privasi: jumlah pelacak & iklan yang
    /// TERDETEKSI diblokir dalam 7 hari terakhir, dihitung dari
    /// beban halaman yang gagal dan cocok dengan daftar host
    /// pelacak/iklan MJR Browser — bukan angka dari WebKit (WebKit tidak
    /// melaporkannya) dan bukan ilustrasi.
    private var privacySection: some View {
        Button { showingPrivacyReport = true } label: {
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.title2)
                    Text("\(store.blockStats.snapshot.blocked7)")
                        .font(.title2.weight(.semibold))
                }
                Text(privacyCardText)
                    .font(.subheadline)
                    .multilineTextAlignment(.leading)
            }
            .padding(16)
            .background(Color.mjrSurface, in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.mjrBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
    }

    private var privacyCardText: String {
        let snap = store.blockStats.snapshot
        if store.browserSettings.adBlockEnabled {
            return "Dalam tujuh hari terakhir, \(snap.blocked7) pelacak & iklan terdeteksi diblokir di \(snap.sites7) situs web. AdBlock aktif dengan daftar Ghostery dan \(store.browserSettings.customBlockFilters.count) filter kustom."
        }
        return "Dalam tujuh hari terakhir, Anda mengunjungi \(distinctHostsLast7Days) situs web. AdBlock nonaktif — nyalakan untuk memblokir pelacak & iklan."
    }

    private var readingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Daftar Bacaan").font(.title3.weight(.semibold))
            VStack(spacing: 0) {
                ForEach(Array(store.readingList.prefix(4))) { item in
                    Button {
                        if let url = URL(string: item.urlString) { session.navigateSelected(to: url) }
                    } label: {
                        HStack(spacing: 10) {
                            FaviconView(host: URL(string: item.urlString)?.host ?? "", size: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title.isEmpty ? item.urlString : item.title)
                                    .font(.subheadline)
                                    .foregroundStyle(item.read ? .secondary : .primary)
                                    .lineLimit(1)
                                Text(URL(string: item.urlString)?.host ?? item.urlString)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(Color.mjrSurface, in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.mjrBorder, lineWidth: 1))
        }
        .padding(.horizontal, 20)
    }

    /// Entri riwayat terbaru per host: satu kartu per situs, yang
    /// terakhir dikunjungi.
    private var recentItems: [BrowserHistoryEntry] {
        var latestByHost: [String: BrowserHistoryEntry] = [:]
        for entry in store.browserHistory {
            guard let host = mjrHost(entry.urlString) else { continue }
            if let current = latestByHost[host] {
                if entry.date > current.date { latestByHost[host] = entry }
            } else {
                latestByHost[host] = entry
            }
        }
        return Array(latestByHost.values.sorted { $0.date > $1.date }.prefix(4))
    }

    /// Situs yang paling sering dikunjungi: dihitung dari seluruh
    /// riwayat, satu kartu per host dengan jumlah kunjungannya.
    private var frequentItems: [(entry: BrowserHistoryEntry, count: Int)] {
        var latestByHost: [String: BrowserHistoryEntry] = [:]
        var counts: [String: Int] = [:]
        for entry in store.browserHistory {
            guard let host = mjrHost(entry.urlString) else { continue }
            counts[host, default: 0] += 1
            if let current = latestByHost[host] {
                if entry.date > current.date { latestByHost[host] = entry }
            } else {
                latestByHost[host] = entry
            }
        }
        let items = latestByHost.map { (entry: $0.value, count: counts[$0.key] ?? 0) }
        return Array(items.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.entry.date > $1.entry.date
        }.prefix(4))
    }

    private func historyCardGrid(title: String, cards: [(entry: BrowserHistoryEntry, footnote: String)]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title3.weight(.semibold))
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                ForEach(cards.indices, id: \.self) { i in
                    let item = cards[i].entry
                    let host = mjrHost(item.urlString) ?? item.urlString
                    Button {
                        if let url = URL(string: item.urlString) { session.navigateSelected(to: url) }
                    } label: {
                        VStack(alignment: .leading, spacing: 0) {
                            ZStack {
                                Color.mjrSurfaceMuted
                                FaviconView(host: URL(string: item.urlString)?.host ?? "", size: 44)
                            }
                            .frame(height: 96)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title.isEmpty ? host : item.title)
                                    .font(.subheadline.weight(.semibold)).lineLimit(2)
                                Text(host).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                Text(cards[i].footnote).font(.subheadline).foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .background(Color.mjrSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.mjrBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 20)
    }

    /// Baris padat "Terakhir Dikunjungi" / "Sering Dikunjungi" di Mac
    /// (v1.1.19 mock): satu baris per situs (favicon + judul + host +
    /// catatan) dalam kartu tembus pandang, bukan kartu besar 2 kolom.
    private func historyCompactRows(title: String, cards: [(entry: BrowserHistoryEntry, footnote: String)]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title3.weight(.semibold))
            VStack(spacing: 0) {
                ForEach(cards.indices, id: \.self) { i in
                    let item = cards[i].entry
                    let host = mjrHost(item.urlString) ?? item.urlString
                    Button {
                        if let url = URL(string: item.urlString) { session.navigateSelected(to: url) }
                    } label: {
                        HStack(spacing: 10) {
                            FaviconView(host: URL(string: item.urlString)?.host ?? "", size: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title.isEmpty ? host : item.title)
                                    .font(.subheadline).lineLimit(1)
                                Text(host)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Text(cards[i].footnote)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)
                    if i < cards.count - 1 { Divider().padding(.leading, 52) }
                }
            }
            .mjrGlassCard(cornerRadius: 16)
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.mjrBorder, lineWidth: 1))
        }
        .padding(.horizontal, 20)
    }

    /// Baris padat "Rekomendasi" di Mac (v1.1.19 mock): sama seperti
    /// historyCompactRows, dari daftar kurasi bawaan.
    private func recommendedCompactRows() -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rekomendasi").font(.title3.weight(.semibold))
            VStack(spacing: 0) {
                ForEach(Self.recommendedSites.indices, id: \.self) { i in
                    let site = Self.recommendedSites[i]
                    Button {
                        if let url = URL(string: site.url) { session.navigateSelected(to: url) }
                    } label: {
                        HStack(spacing: 10) {
                            FaviconView(host: site.host, size: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(site.title)
                                    .font(.subheadline).lineLimit(1)
                                Text(site.host)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)
                    if i < Self.recommendedSites.count - 1 { Divider().padding(.leading, 52) }
                }
            }
            .mjrGlassCard(cornerRadius: 16)
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.mjrBorder, lineWidth: 1))
        }
        .padding(.horizontal, 20)
    }

    private var recentSection: some View {
        Group {
            if MacSupport.isMac {
                historyCompactRows(title: "Terakhir Dikunjungi", cards: recentItems.map { (entry: $0, footnote: relativeDayString($0.date)) })
            } else {
                historyCardGrid(title: "Terakhir Dikunjungi", cards: recentItems.map { (entry: $0, footnote: relativeDayString($0.date)) })
            }
        }
    }

    private var frequentSection: some View {
        Group {
            if MacSupport.isMac {
                historyCompactRows(title: "Sering Dikunjungi", cards: frequentItems.map { (entry: $0.entry, footnote: "\($0.count) kunjungan") })
            } else {
                historyCardGrid(title: "Sering Dikunjungi", cards: frequentItems.map { (entry: $0.entry, footnote: "\($0.count) kunjungan") })
            }
        }
    }

    /// Daftar kurasi bawaan — saran statis, bukan data. Tidak ada
    /// sinkronisasi atau rekomendasi berbasis perilaku.
    private static let recommendedSites: [(title: String, host: String, url: String)] = [
        ("Wikipedia", "id.wikipedia.org", "https://id.wikipedia.org"),
        ("YouTube", "www.youtube.com", "https://www.youtube.com"),
        ("GitHub", "github.com", "https://github.com"),
        ("Stack Overflow", "stackoverflow.com", "https://stackoverflow.com"),
        ("MDN Web Docs", "developer.mozilla.org", "https://developer.mozilla.org"),
        ("Kompas", "www.kompas.com", "https://www.kompas.com"),
        ("detikcom", "www.detik.com", "https://www.detik.com"),
        ("Tokopedia", "www.tokopedia.com", "https://www.tokopedia.com"),
    ]

    private var recommendedSection: some View {
        Group {
            if MacSupport.isMac {
                recommendedCompactRows()
            } else {
                recommendedSectionGrid
            }
        }
    }

    private var recommendedSectionGrid: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rekomendasi").font(.title3.weight(.semibold))
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                ForEach(Self.recommendedSites.indices, id: \.self) { i in
                    let site = Self.recommendedSites[i]
                    Button {
                        if let url = URL(string: site.url) { session.navigateSelected(to: url) }
                    } label: {
                        VStack(alignment: .leading, spacing: 0) {
                            ZStack {
                                Color.mjrSurfaceMuted
                                FaviconView(host: site.host, size: 44)
                            }
                            .frame(height: 96)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(site.title)
                                    .font(.subheadline.weight(.semibold)).lineLimit(2)
                                Text(site.host).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .background(Color.mjrSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.mjrBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 20)
    }

    private func relativeDayString(_ date: Date) -> String {
        let startToday = Calendar.current.startOfDay(for: Date())
        let startDate = Calendar.current.startOfDay(for: date)
        let days = Calendar.current.dateComponents([.day], from: startDate, to: startToday).day ?? 0
        if days <= 0 { return "Hari Ini" }
        if days == 1 { return "Kemarin" }
        if days < 7 { return "\(days) hari lalu" }
        let weeks = days / 7
        if weeks == 1 { return "Minggu lalu" }
        return "\(weeks) minggu lalu"
    }

    @ViewBuilder
    private func startPageSectionView(_ section: StartPageSectionConfig) -> some View {
        switch section.id {
        case "favorites":
            favoritesSection
        case "privacy":
            if !MacSupport.isMac { privacySection }
        case "reading":
            if !store.readingList.isEmpty { readingSection }
        case "recent":
            if !recentItems.isEmpty { recentSection }
        case "frequent":
            if !frequentItems.isEmpty { frequentSection }
        case "recommended":
            recommendedSection
        default:
            EmptyView()
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Spacer().frame(height: 8)
                if session.selectedTab?.isIncognito == true {
                    Label("Mode Incognito — riwayat, cookie, dan login tidak disimpan di tab ini.", systemImage: "theatermasks.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .mjrGlassCapsule()
                        .padding(.horizontal, 20)
                }
                // Search + hint as ONE joined card (the mockup): the
                // hint strip is fused to the bottom of the search row,
                // no gap, straight seam, rounded outer corners only.
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Cari dengan \(store.browserSettings.searchEngine)…", text: $query)
                            .focused($searchFocused)
                            .autocapitalization(.none).autocorrectionDisabled()
                            .onSubmit { submitSearch() }
                            .submitLabel(.search)
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        }
                        Button { showingVoiceSearch = true } label: {
                            Image(systemName: "mic.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        if MacSupport.isMac {
                            Button { showingPrivacyReport = true } label: {
                                Image(systemName: "shield.lefthalf.filled")
                                    .foregroundStyle(adBlockOn ? Color.mjrAccent : .secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        Button { pasteLink() } label: {
                            Label("Paste Link", systemImage: "doc.on.clipboard")
                                .font(.subheadline)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(Color.mjrSurfaceMuted, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        Button { showingQRScanner = true } label: {
                            Image(systemName: "qrcode.viewfinder").foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(Color.mjrSurface)
                }
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 24, bottomLeadingRadius: 16, bottomTrailingRadius: 16, topTrailingRadius: 24))
                .overlay(UnevenRoundedRectangle(topLeadingRadius: 24, bottomLeadingRadius: 16, bottomTrailingRadius: 16, topTrailingRadius: 24).stroke(Color.mjrBorder, lineWidth: 1))
                .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                .padding(.horizontal, 20)

                ForEach(store.browserSettings.startPageSections) { section in
                    if section.visible {
                        startPageSectionView(section)
                    }
                }
                Button("Edit") { showingCustomizeStartPage = true }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 22).padding(.vertical, 9)
                    .mjrGlassCapsule()
                    .overlay(Capsule().stroke(Color.mjrBorder, lineWidth: 1))
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                // Clearance so the card + footer scroll fully above the
                // floating navbar and the tab bar instead of hiding
                // underneath them.
                Spacer().frame(height: 8)
            }
            .padding(.top, 12)
            .padding(.bottom, 140)
        }
        .background(Color(.systemBackground))
        .sheet(isPresented: $showingAddBookmark) { AddBookmarkView() }
        .sheet(isPresented: $showingVoiceSearch) { VoiceSearchSheet { text in query = text; submitSearch() } }
        .sheet(isPresented: $showingQRScanner) { QRScannerView { code in handlePastedOrScannedText(code) } }
        .sheet(isPresented: $showingPrivacyReport) { PrivacyReportDetailView() }
        .sheet(isPresented: $showingCustomizeStartPage) { CustomizeStartPageView() }
    }

    private func submitSearch() {
        guard let url = resolveAddressInput(query, engine: store.browserSettings.searchEngine) else { return }
        searchFocused = false
        session.navigateSelected(to: url)
    }

    private func pasteLink() {
        guard let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return }
        handlePastedOrScannedText(text)
    }

    /// A pasted or scanned link opens straight in the tab (the
    /// browser's download capture and media scan run on it, as the
    /// hint under the search bar promises); other text lands in the
    /// search field for the user to review and submit.
    private func handlePastedOrScannedText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let lower = trimmed.lowercased()
        let looksLikeURL = lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || (!trimmed.contains(" ") && trimmed.contains("."))
        if looksLikeURL {
            let normalized = (lower.hasPrefix("http://") || lower.hasPrefix("https://")) ? trimmed : "https://" + trimmed
            if let url = URL(string: normalized) {
                query = ""
                session.navigateSelected(to: url)
                return
            }
        }
        query = trimmed
        searchFocused = true
    }

}

/// Voice search for the start page mic button: live Indonesian
/// transcription flows into the search field; tapping Cari submits it.
struct VoiceSearchSheet: View {
    var onSearch: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var transcriber = SpeechTranscriber()

    var body: some View {
        VStack(spacing: 20) {
            Text("Pencarian Suara").font(.headline)
            Image(systemName: transcriber.isRecording ? "mic.fill" : "mic.slash.fill")
                .font(.largeTitle)
                .foregroundStyle(transcriber.isRecording ? Color.mjrAccent : Color.secondary)
                .frame(width: 72, height: 72)
                .background(Color.mjrSurfaceMuted, in: Circle())
            Text(transcriber.liveText.isEmpty ? "Bicara sekarang…" : transcriber.liveText)
                .font(.title3)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            if let errorMessage = transcriber.errorMessage {
                Text(errorMessage)
                    .font(.footnote).foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            HStack(spacing: 12) {
                Button("Batal") { transcriber.stop(); dismiss() }
                    .buttonStyle(.bordered)
                Button(transcriber.isRecording ? "Berhenti" : "Mulai Bicara") { transcriber.toggle() }
                    .buttonStyle(.bordered)
                Button("Cari") {
                    let text = transcriber.liveText.trimmingCharacters(in: .whitespacesAndNewlines)
                    transcriber.stop()
                    dismiss()
                    if !text.isEmpty { onSearch(text) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(transcriber.liveText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.vertical, 24)
        .presentationDetents([.medium])
        .onAppear { transcriber.toggle() }
        .onDisappear { transcriber.stop() }
    }
}


struct AddBookmarkView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    @State private var title = ""
    @State private var urlString = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("Nama", text: $title)
                TextField("Alamat (https://…)", text: $urlString)
                    .autocapitalization(.none).autocorrectionDisabled()
            }
            .navigationTitle("Favorit baru")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Batal") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Tambah") {
                        let raw = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !title.isEmpty, !raw.isEmpty else { return }
                        let normalized = raw.hasPrefix("http://") || raw.hasPrefix("https://") ? raw : "https://" + raw
                        guard URL(string: normalized) != nil else { return }
                        store.browserSettings.bookmarks.append(BrowserBookmark(title: title, urlString: normalized))
                        store.saveBrowserSettings()
                        dismiss()
                    }
                }
            }
        }
    }
}

/// Host ternormalisasi (huruf kecil, tanpa "www.") untuk
/// pengelompokan riwayat per situs. Nil untuk URL tanpa host
/// (halaman awal, about:blank).
private func mjrHost(_ urlString: String) -> String? {
    guard let host = URL(string: urlString)?.host?.lowercased(), !host.isEmpty else { return nil }
    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
}

/// Detail Laporan Privasi gaya Safari: statistik pemblokiran yang
/// terdeteksi dari halaman (beban gagal yang cocok dengan daftar
/// host pelacak/iklan MJR Browser — WebKit tidak melaporkan pemblokiran,
/// jadi tidak ada hitungan resmi) plus statistik 30 hari terakhir
/// dari riwayat di perangkat ini. Tidak ada angka yang dibuat-buat.
struct PrivacyReportDetailView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss

    private var cutoff30: Date { Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? .distantPast }
    private var recentHistory: [BrowserHistoryEntry] { store.browserHistory.filter { $0.date >= cutoff30 } }
    private var distinctHosts: Int { Set(recentHistory.compactMap { mjrHost($0.urlString) }).count }
    private var mostVisitedHosts: [(host: String, count: Int)] {
        var counts: [String: Int] = [:]
        for entry in recentHistory {
            if let h = mjrHost(entry.urlString) { counts[h, default: 0] += 1 }
        }
        return counts.sorted { $0.value > $1.value }.prefix(10).map { (host: $0.key, count: $0.value) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("AdBlock memblokir iklan dan pelacak berdasarkan daftar aturan Ghostery dan filter kustom Anda. Jumlah diblokir dihitung dari beban halaman yang gagal dan cocok dengan daftar host pelacak/iklan — terdeteksi dari halaman, karena WebKit tidak melaporkan pemblokirannya. Semua data disimpan di perangkat ini dan tidak dikirim ke mana pun.")
                        .font(.subheadline)
                    Text("7 hari terakhir")
                        .font(.subheadline).foregroundStyle(.secondary)
                    HStack(spacing: 0) {
                        statBox(label: "Pelacak & iklan diblokir", value: "\(store.blockStats.snapshot.blocked7)")
                        Divider().frame(height: 44)
                        statBox(label: "Situs dengan blokir", value: "\(store.blockStats.snapshot.sites7)")
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Pelacak & iklan paling sering diblokir")
                            .font(.headline)
                        if store.blockStats.snapshot.topHosts.isEmpty {
                            Text("Belum ada blokir terdeteksi. Buka beberapa situs dengan AdBlock aktif.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        } else {
                            ForEach(store.blockStats.snapshot.topHosts.prefix(5), id: \.host) { item in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.host).font(.subheadline)
                                        Text("Diblokir oleh Pelindung").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("\(item.count)").font(.subheadline.weight(.semibold))
                                }
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Situs dengan blokir paling banyak")
                            .font(.headline)
                        if store.blockStats.snapshot.topPages.isEmpty {
                            Text("Belum ada blokir terdeteksi.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        } else {
                            ForEach(store.blockStats.snapshot.topPages.prefix(5), id: \.host) { item in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.host).font(.subheadline)
                                        Text(blockedPageSubtitle(item)).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("\(item.count)").font(.subheadline.weight(.semibold))
                                }
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Daftar sepanjang waktu")
                            .font(.headline)
                        if store.blockStats.snapshot.topHosts.isEmpty {
                            Text("Belum ada data.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        } else {
                            ForEach(store.blockStats.snapshot.topHosts, id: \.host) { item in
                                HStack {
                                    Text(item.host).font(.subheadline)
                                    Spacer()
                                    Text("\(item.count)").font(.subheadline.weight(.semibold))
                                }
                            }
                        }
                    }
                    Text("30 hari terakhir")
                        .font(.subheadline).foregroundStyle(.secondary)
                    HStack(spacing: 0) {
                        statBox(label: "Situs web dikunjungi", value: "\(distinctHosts)")
                        Divider().frame(height: 44)
                        statBox(label: "Filter kustom", value: "\(store.browserSettings.customBlockFilters.count)")
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Situs web yang paling sering dikunjungi")
                            .font(.headline)
                        if mostVisitedHosts.isEmpty {
                            Text("Belum ada riwayat 30 hari terakhir.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        } else {
                            let maxCount = max(1, mostVisitedHosts.map { $0.count }.max() ?? 1)
                            ForEach(mostVisitedHosts.indices, id: \.self) { i in
                                let item = mostVisitedHosts[i]
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.host).font(.subheadline)
                                    HStack(spacing: 8) {
                                        Capsule().fill(Color.green)
                                            .frame(width: 20 + 56 * CGFloat(item.count) / CGFloat(maxCount), height: 6)
                                        Text("\(item.count)").font(.subheadline).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    Text("Tab privat tidak menyimpan riwayat, jadi tidak dihitung di sini.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Laporan Privasi")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.blue)
                    }
                }
            }
        }
    }

    private func blockedPageSubtitle(_ item: (host: String, count: Int)) -> String {
        let visits = recentHistory.filter { mjrHost($0.urlString) == item.host }.count
        if visits > 0 {
            return String(format: "Rata-rata %.1f diblokir per kunjungan", Double(item.count) / Double(visits))
        }
        return "\(item.count) diblokir"
    }

    private func statBox(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Sheet "Sesuaikan Laman Mulai" gaya Safari: saklar per seksi +
/// seret untuk mengubah urutan. Hanya seksi yang memang ada di
/// MJR Browser yang ditampilkan (tanpa sinkronisasi iCloud / wallpaper,
/// karena fiturnya tidak ada — tidak dibuat-buat).
struct CustomizeStartPageView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach($store.browserSettings.startPageSections) { $section in
                        HStack(spacing: 12) {
                            Image(systemName: $section.wrappedValue.icon)
                                .font(.title3)
                                .frame(width: 28)
                            Text($section.wrappedValue.title)
                            Spacer()
                            Toggle("", isOn: $section.visible)
                                .labelsHidden()
                        }
                    }
                    .onMove { store.browserSettings.startPageSections.move(fromOffsets: $0, toOffset: $1) }
                } header: {
                    Text("Seksi Laman Mulai")
                } footer: {
                    Text("Matikan seksi untuk menyembunyikannya dari halaman awal. Seret gagang di kanan untuk mengubah urutan tampilnya.")
                }
            }
            .environment(\.editMode, .constant(EditMode.active))
            .navigationTitle("Sesuaikan Laman Mulai")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .onChange(of: store.browserSettings.startPageSections) { _ in store.saveBrowserSettings() }
        }
    }
}

// MARK: - History, bookmarks, clear browsing data, reader mode

struct BrowserHistoryEntry: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var urlString: String
    var date: Date = Date()
}

struct ReadingListItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var urlString: String
    var date: Date = Date()
    var read: Bool = false
}

/// Back/forward history of the current tab (WKBackForwardList),
/// shown from a long-press on the back button / the ⋯ menu.
/// Tapping an entry jumps straight to it, like Safari's history menu.
struct BackForwardHistoryView: View {
    @ObservedObject var session: BrowserSession
    var forward: Bool
    @Environment(\.dismiss) var dismiss

    private var items: [WKBackForwardListItem] {
        forward ? session.forwardListItems() : session.backListItems().reversed()
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Button {
                        session.go(to: item)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title?.isEmpty == false ? (item.title ?? "") : item.url.absoluteString)
                                .lineLimit(1)
                            Text(item.url.absoluteString)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            }
            .navigationTitle(forward ? "Riwayat maju" : "Riwayat mundur")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Tutup") { dismiss() } } }
            .overlay {
                if items.isEmpty {
                    Text("Tidak ada riwayat.").foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct HistoryView: View {
    @EnvironmentObject var store: DownloadStore
    @ObservedObject var session: BrowserSession
    @Environment(\.dismiss) var dismiss
    @State private var query = ""
    @State private var showingClearConfirm = false

    private var filtered: [BrowserHistoryEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = store.browserHistory.reversed()
        guard !q.isEmpty else { return Array(all) }
        return all.filter { $0.title.lowercased().contains(q) || $0.urlString.lowercased().contains(q) }
    }

    private var grouped: [(String, [BrowserHistoryEntry])] {
        var dict: [String: [BrowserHistoryEntry]] = [:]
        var order: [String] = []
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let yesterday = cal.date(byAdding: .day, value: -1, to: today) ?? today
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "id_ID")
        fmt.dateStyle = .medium
        fmt.timeStyle = .none
        for e in filtered {
            let day = cal.startOfDay(for: e.date)
            let label = day == today ? "Hari ini" : (day == yesterday ? "Kemarin" : fmt.string(from: e.date))
            if dict[label] == nil { dict[label] = []; order.append(label) }
            dict[label]?.append(e)
        }
        return order.map { ($0, dict[$0] ?? []) }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    var body: some View {
        NavigationStack {
            List {
                if store.browserHistory.isEmpty {
                    Text("Belum ada riwayat. Halaman yang dibuka di tab biasa tercatat di sini; tab samaran tidak pernah mencatat riwayat.")
                        .foregroundStyle(.secondary)
                } else if filtered.isEmpty {
                    Text("Tidak ada yang cocok dengan pencarian.").foregroundStyle(.secondary)
                } else {
                    ForEach(grouped, id: \.0) { label, entries in
                        Section(label) {
                            ForEach(entries) { entry in
                                Button {
                                    if let url = URL(string: entry.urlString) {
                                        session.navigateSelected(to: url)
                                    }
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.title.isEmpty ? (URL(string: entry.urlString)?.host ?? entry.urlString) : entry.title)
                                            .lineLimit(1)
                                        HStack(spacing: 6) {
                                            Text(URL(string: entry.urlString)?.host ?? entry.urlString)
                                            Text(Self.timeFormatter.string(from: entry.date))
                                        }
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) { store.removeHistoryEntry(id: entry.id) } label: {
                                        Label("Hapus", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: "Cari riwayat…")
            .navigationTitle("Riwayat")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Tutup") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Hapus Semua", role: .destructive) { showingClearConfirm = true }
                        .disabled(store.browserHistory.isEmpty)
                }
            }
            .confirmationDialog("Hapus seluruh riwayat?", isPresented: $showingClearConfirm, titleVisibility: .visible) {
                Button("Hapus Semua", role: .destructive) { store.clearBrowserHistory() }
                Button("Batal", role: .cancel) {}
            }
        }
    }
}

struct BookmarksView: View {
    @EnvironmentObject var store: DownloadStore
    @ObservedObject var session: BrowserSession
    @Environment(\.dismiss) var dismiss
    @State private var query = ""
    @State private var showingAdd = false
    @State private var editing: BrowserBookmark?
    @State private var showingImporter = false
    @State private var importResult: String?

    private var filtered: [BrowserBookmark] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.browserSettings.bookmarks }
        return store.browserSettings.bookmarks.filter { $0.title.lowercased().contains(q) || $0.urlString.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("Tambah bookmark…") { showingAdd = true }
                    Button("Impor dari Safari / Chrome…") { showingImporter = true }
                    Text("iOS tidak mengizinkan aplikasi membaca bookmark Safari atau Chrome langsung. Ekspor dulu dari komputer (Safari: File > Ekspor Bookmark; Chrome: Pengelola Bookmark > Ekspor bookmark), lalu pilih file HTML-nya di sini.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Bookmark (\(filtered.count))") {
                    if filtered.isEmpty {
                        Text("Belum ada bookmark.").foregroundStyle(.secondary)
                    }
                    ForEach(filtered) { mark in
                        Button {
                            if let url = URL(string: mark.urlString) { session.navigateSelected(to: url) }
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mark.title).lineLimit(1)
                                Text(URL(string: mark.urlString)?.host ?? mark.urlString)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                store.browserSettings.bookmarks.removeAll { $0.id == mark.id }
                                store.saveBrowserSettings()
                            } label: { Label("Hapus", systemImage: "trash") }
                        }
                        .swipeActions(edge: .leading) {
                            Button { editing = mark } label: { Label("Ubah", systemImage: "pencil") }
                                .tint(.blue)
                        }
                    }
                }
                if let importResult {
                    Section { Text(importResult) }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: "Cari bookmark…")
            .navigationTitle("Bookmark")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Tutup") { dismiss() } } }
            .sheet(isPresented: $showingAdd) { AddBookmarkView() }
            .sheet(item: $editing) { mark in EditBookmarkView(bookmark: mark) }
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [UTType.html], allowsMultipleSelection: false) { result in
                guard let url = try? result.get().first else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url),
                      let html = String(data: data, encoding: .utf8) else {
                    importResult = "File tidak bisa dibaca."
                    return
                }
                let parsed = Self.parseBookmarkHTML(html)
                let existing = Set(store.browserSettings.bookmarks.map(\.urlString))
                let fresh = parsed.filter { !existing.contains($0.urlString) }
                store.browserSettings.bookmarks.append(contentsOf: fresh)
                store.saveBrowserSettings()
                importResult = fresh.isEmpty
                    ? "Tidak ada bookmark baru — semuanya sudah ada."
                    : "\(fresh.count) bookmark diimpor."
            }
        }
    }

    /// Netscape bookmark HTML: the format Safari and Chrome export.
    static func parseBookmarkHTML(_ html: String) -> [BrowserBookmark] {
        var out: [BrowserBookmark] = []
        let pattern = "<a[^>]+href=\"([^\"]+)\"[^>]*>([^<]*)</a>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return out }
        let range = NSRange(html.startIndex..., in: html)
        for m in regex.matches(in: html, range: range) {
            guard let hrefRange = Range(m.range(at: 1), in: html),
                  let titleRange = Range(m.range(at: 2), in: html) else { continue }
            let href = String(html[hrefRange])
            let title = String(html[titleRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard href.hasPrefix("http://") || href.hasPrefix("https://") else { continue }
            out.append(BrowserBookmark(title: title.isEmpty ? href : title, urlString: href))
        }
        return out
    }
}

struct EditBookmarkView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    var bookmark: BrowserBookmark
    @State private var title = ""
    @State private var urlString = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("Nama", text: $title)
                TextField("Alamat (https://…)", text: $urlString)
                    .autocapitalization(.none).autocorrectionDisabled()
            }
            .navigationTitle("Ubah bookmark")
            .onAppear {
                title = bookmark.title
                urlString = bookmark.urlString
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Batal") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Simpan") {
                        let raw = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !title.isEmpty, !raw.isEmpty else { return }
                        let normalized = raw.hasPrefix("http://") || raw.hasPrefix("https://") ? raw : "https://" + raw
                        guard URL(string: normalized) != nil else { return }
                        if let idx = store.browserSettings.bookmarks.firstIndex(where: { $0.id == bookmark.id }) {
                            store.browserSettings.bookmarks[idx] = BrowserBookmark(id: bookmark.id, title: title, urlString: normalized)
                            store.saveBrowserSettings()
                        }
                        dismiss()
                    }
                }
            }
        }
    }
}

struct ClearDataView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    @State private var clearHistory = true
    @State private var clearCookies = true
    @State private var clearCache = true
    @State private var clearSiteData = false
    @State private var showingConfirm = false
    @State private var result: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Hapus") {
                    Toggle("Riwayat penjelajahan", isOn: $clearHistory)
                    Toggle("Cookie", isOn: $clearCookies)
                    Toggle("Cache", isOn: $clearCache)
                    Toggle("Semua data situs web", isOn: $clearSiteData)
                }
                Section {
                    Text("Cookie dan cache yang dihapus berlaku untuk tab biasa. Tab samaran memakai penyimpanan terpisah yang hilang sendiri saat tab ditutup. Bookmark dan favorit tidak ikut terhapus.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let result {
                    Section { Text(result) }
                }
            }
            .navigationTitle("Hapus Data Penjelajahan")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Batal") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Hapus") { showingConfirm = true }
                        .disabled(!clearHistory && !clearCookies && !clearCache && !clearSiteData)
                }
            }
            .confirmationDialog("Hapus data yang dipilih?", isPresented: $showingConfirm, titleVisibility: .visible) {
                Button("Hapus", role: .destructive) { performClear() }
                Button("Batal", role: .cancel) {}
            }
        }
    }

    private func performClear() {
        if clearHistory { store.clearBrowserHistory() }
        var types: [String] = []
        if clearCookies { types.append(WKWebsiteDataTypeCookies) }
        if clearCache { types += [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache] }
        if clearSiteData { types = Array(WKWebsiteDataStore.allWebsiteDataTypes()) }
        guard !types.isEmpty else {
            result = "Riwayat dihapus."
            return
        }
        result = "Menghapus…"
        let dataStore = WKWebsiteDataStore.default()
        let typeSet = Set(types)
        // Satu panggilan removeData (v1.2.10): rantai fetch-then-remove
        // menggantung selamanya bila fetchDataRecords tidak pernah
        // memanggil completion — semua tipe kena (Cache, Cookie, data
        // situs), bukan satu tipe saja, dibuktikan bisect 2026-12-08.
        // Timeout 8 detik memastikan sheet tidak pernah macet lagi.
        var finished = false
        let finish: (String) -> Void = { message in
            guard !finished else { return }
            finished = true
            result = message
        }
        dataStore.removeData(ofTypes: typeSet, modifiedSince: Date.distantPast) {
            DispatchQueue.main.async { finish("Selesai: data yang dipilih sudah dihapus.") }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            finish("Penghapusan tidak merespons dalam 8 detik — tutup sheet ini dan periksa apakah datanya sudah terhapus.")
        }
    }
}

struct ReaderWebView: UIViewRepresentable {
    var html: String
    var fontSize: Int

    func makeUIView(context: Context) -> WKWebView {
        WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        webView.loadHTMLString(html, baseURL: nil)
    }
}

struct ReaderView: View {
    var title: String
    var articleHTML: String
    @State private var fontSize = 18
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            ReaderWebView(html: readerHTML, fontSize: fontSize)
                .navigationTitle("Mode Baca")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Tutup") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) {
                        HStack {
                            Text("Huruf \(fontSize)")
                            Slider(value: Binding(get: { Double(fontSize) }, set: { fontSize = Int($0) }), in: 14...26, step: 2)
                                .frame(width: 120)
                        }
                    }
                }
        }
    }

    private var readerHTML: String {
        let safeTitle = title
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>body{font-family:-apple-system,Georgia,serif;font-size:\(fontSize)px;line-height:1.65;color:#1c1c1e;padding:20px 22px 40px;max-width:720px;margin:0 auto;word-wrap:break-word;} h1{font-size:1.4em;line-height:1.3;} img{max-width:100%;height:auto;} a{color:#007aff;} pre,code{white-space:pre-wrap;word-wrap:break-word;} @media (prefers-color-scheme: dark){body{color:#f2f2f7;background:#000;}}</style>
        </head><body><h1>\(safeTitle)</h1>\(articleHTML)</body></html>
        """
    }
}

// MARK: - Translate + reading list

struct TranslateView: View {
    var onTranslate: (String, String) -> Void
    @Environment(\.dismiss) var dismiss

    // Languages Apple's on-device Translation supports. Malay and
    // Hindi are NOT supported by Apple, so they are not offered.
    static let languages: [(code: String, name: String)] = [
        ("id", "Indonesia"), ("en", "English"),
        ("zh-CN", "Mandarin (Sederhana)"), ("zh-TW", "Mandarin (Tradisional)"),
        ("ja", "Jepang"), ("ko", "Korea"), ("ar", "Arab"),
        ("nl", "Belanda"), ("es", "Spanyol"), ("fr", "Prancis"),
        ("de", "Jerman"), ("pt", "Portugis"), ("ru", "Rusia"),
        ("pl", "Polandia"), ("th", "Thailand"), ("vi", "Vietnam"),
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Self.languages, id: \.code) { lang in
                        Button { onTranslate(lang.code, lang.name) } label: {
                            Text(lang.name)
                        }
                    }
                }
                Section {
                    Text("Halaman diterjemahkan di perangkat dengan Apple Translation — tanpa logo, tanpa server, dan tetap bisa dipakai luring setelah model bahasa terunduh. URL-nya tetap sama. Muat ulang halaman untuk kembali ke bahasa aslinya. Sebagian halaman yang sangat interaktif mungkin hanya terterjemah sebagian. Membutuhkan iOS 26 atau lebih baru.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Terjemahkan halaman")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Batal") { dismiss() } } }
        }
    }
}

struct ReadingListView: View {
    @EnvironmentObject var store: DownloadStore
    @ObservedObject var session: BrowserSession
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            List {
                if store.readingList.isEmpty {
                    Text("Belum ada yang disimpan. Buka halaman apa pun, lalu ⋯ > Tambah ke Daftar Bacaan untuk membacanya nanti.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.readingList.reversed()) { item in
                        Button {
                            store.setReadingListRead(id: item.id, read: true)
                            if let url = URL(string: item.urlString) { session.navigateSelected(to: url) }
                            dismiss()
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(item.read ? Color.clear : Color.blue)
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title.isEmpty ? (URL(string: item.urlString)?.host ?? item.urlString) : item.title)
                                        .lineLimit(1)
                                    HStack(spacing: 6) {
                                        Text(URL(string: item.urlString)?.host ?? item.urlString)
                                        Text(Self.dateString(item.date))
                                    }
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) { store.removeReadingList(id: item.id) } label: {
                                Label("Hapus", systemImage: "trash")
                            }
                        }
                        .swipeActions(edge: .leading) {
                            Button { store.setReadingListRead(id: item.id, read: !item.read) } label: {
                                Label(item.read ? "Belum dibaca" : "Sudah dibaca", systemImage: item.read ? "circle" : "checkmark.circle")
                            }
                            .tint(.blue)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Daftar Bacaan")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Tutup") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Hapus yang sudah dibaca", role: .destructive) { store.clearReadItems() }
                        .disabled(!store.readingList.contains { $0.read })
                }
            }
        }
    }

    static func dateString(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "id_ID")
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: date)
    }
}

// MARK: - Tab overview (recent tabs, groups & private tabs — Chrome/Safari style)

enum OverviewDestination: Hashable {
    case group(UUID)
    case inactive
}

struct TabOverviewView: View {
    @EnvironmentObject var store: DownloadStore
    @ObservedObject var session: BrowserSession
    @Environment(\.dismiss) var dismiss
    var onAskAI: () -> Void
    @State private var filterText = ""
    @State private var showingNewGroup = false
    @State private var newGroupName = ""
    @State private var newGroupColor: Int = BrowserTabGroup.presetColors[0]
    @State private var dropTargetID: UUID?
    @FocusState private var filterFocused: Bool

    private func matches(_ tab: BrowserTabState) -> Bool {
        guard !filterText.isEmpty else { return true }
        let q = filterText.lowercased()
        return tab.displayTitle.lowercased().contains(q) || tab.host.lowercased().contains(q)
    }

    var filteredNormalTabs: [BrowserTabState] { session.normalTabs.filter(matches) }
    var filteredPrivateTabs: [BrowserTabState] { session.privateTabs.filter(matches) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                segmentedPill
                searchRow
                ScrollView {
                    VStack(spacing: 14) {
                        switch session.overviewMode {
                        case .tabs:
                            if !session.inactiveTabs.isEmpty { inactiveRow }
                            tabGrid(tabs: filteredNormalTabs)
                            if filteredNormalTabs.isEmpty {
                                Text("Tidak ada tab yang cocok.").foregroundStyle(.secondary).padding(.top, 24)
                            }
                        case .privateTabs:
                            if filteredPrivateTabs.isEmpty {
                                privateEmptyState
                            } else {
                                tabGrid(tabs: filteredPrivateTabs)
                            }
                        case .groups:
                            groupsList
                        }
                    }
                    .padding(16)
                }
                bottomBar
            }
            .navigationDestination(for: OverviewDestination.self) { dest in
                switch dest {
                // The detail views are pushed onto this stack: their own
                // dismiss() only pops back to the grid, so tab selection
                // must close the whole overview cover via THIS view's
                // dismiss (the cover root), or the tap looks dead.
                case .group(let id): GroupDetailView(session: session, groupID: id) { tabID in
                    session.select(tabID)
                    dismiss()
                }
                case .inactive: InactiveTabsView(session: session) { tabID in
                    session.select(tabID)
                    dismiss()
                }
                }
            }
            .sheet(isPresented: $showingNewGroup) { newGroupSheet }
        }
        .onAppear { session.captureAllThumbnails() }
    }

    private var segmentedPill: some View {
        HStack(spacing: 0) {
            segmentButton(mode: .privateTabs) {
                Image(systemName: "theatermasks.fill").font(.body)
            }
            segmentButton(mode: .tabs) {
                Text("\(session.normalTabs.count)")
                    .font(.headline)
                    .padding(.horizontal, 10).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.5), lineWidth: 1.5))
            }
            segmentButton(mode: .groups) {
                Image(systemName: "square.grid.2x2").font(.body)
            }
        }
        .padding(4)
        .background(Color(.secondarySystemBackground), in: Capsule())
        .padding(.horizontal, 60)
        .padding(.top, 14)
    }

    private func segmentButton<Content: View>(mode: OverviewMode, @ViewBuilder label: () -> Content) -> some View {
        let selected = session.overviewMode == mode
        return Button { session.overviewMode = mode } label: {
            label()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(selected ? Color(.systemBackground) : Color.clear, in: Capsule())
                .shadow(color: .black.opacity(selected ? 0.15 : 0), radius: 4, y: 1)
        }
        .buttonStyle(.plain)
    }

    private var searchRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Cari tab…", text: $filterText)
                    .focused($filterFocused)
                    .autocapitalization(.none).autocorrectionDisabled()
                if !filterText.isEmpty {
                    Button { filterText = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .mjrGlassCapsule()
            Menu {
                Button { showingNewGroup = true } label: { Label("Buat grup baru", systemImage: "folder.badge.plus") }
                Button(role: .destructive) {
                    let ids = session.tabs.map(\.id)
                    for id in ids { session.closeTab(id) }
                    dismiss()
                } label: { Label("Tutup semua tab", systemImage: "xmark") }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .frame(width: 38, height: 38)
                    .mjrGlassDisc()
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 38, height: 38)
                    .mjrGlassDisc()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private var inactiveRow: some View {
        NavigationLink(value: OverviewDestination.inactive) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tab tidak aktif").font(.headline)
                    Text("Tab tidak digunakan selama 21 hari").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(session.inactiveTabs.count)").font(.headline)
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }

    private enum TabGridItem: Identifiable {
        case tab(BrowserTabState)
        case group(BrowserTabGroup)
        var id: UUID {
            switch self {
            case .tab(let t): return t.id
            case .group(let g): return g.id
            }
        }
    }

    /// Tabs that belong to a group collapse into one folder card in
    /// the grid (the first member's slot); ungrouped tabs stay as
    /// individual cards. This is what makes "Buat grup baru dari tab
    /// ini" visible: without it the grouped tab kept sitting in the
    /// grid with only a tiny color dot, looking like nothing happened.
    private func gridItems(for tabs: [BrowserTabState]) -> [TabGridItem] {
        var items: [TabGridItem] = []
        var seenGroups: Set<UUID> = []
        for tab in tabs {
            if let g = session.group(of: tab) {
                guard !seenGroups.contains(g.id) else { continue }
                seenGroups.insert(g.id)
                items.append(.group(g))
            } else {
                items.append(.tab(tab))
            }
        }
        return items
    }

    private func tabGrid(tabs: [BrowserTabState]) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 14) {
            ForEach(gridItems(for: tabs)) { item in
                switch item {
                case .tab(let tab):
                    TabCardView(session: session, tab: tab, highlighted: dropTargetID == tab.id) {
                        session.select(tab.id)
                        dismiss()
                    }
                    .onDrag { NSItemProvider(object: tab.id.uuidString as NSString) }
                    .onDrop(of: [UTType.text], delegate: TabDropDelegate(targetID: tab.id, dropTargetID: $dropTargetID) { draggedID in
                        session.mergeTabsIntoGroup(draggedID: draggedID, targetID: tab.id)
                    })
                case .group(let group):
                    NavigationLink(value: OverviewDestination.group(group.id)) {
                        GroupFolderCardView(session: session, group: group, highlighted: dropTargetID == group.id)
                    }
                    .buttonStyle(.plain)
                    .onDrop(of: [UTType.text], delegate: TabDropDelegate(targetID: group.id, dropTargetID: $dropTargetID) { draggedID in
                        session.setTabGroup(draggedID, groupID: group.id)
                    })
                }
            }
        }
    }

    private var privateEmptyState: some View {
        VStack(spacing: 14) {
            Spacer().frame(height: 40)
            ZStack {
                RoundedRectangle(cornerRadius: 26)
                    .stroke(Color.accentColor, lineWidth: 3)
                    .frame(width: 110, height: 110)
                Image(systemName: "theatermasks.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.blue)
            }
            Text("Tab Samaran Anda akan ditampilkan di sini")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            Text("Untuk browsing web secara rahasia, tambahkan tab baru.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer().frame(height: 20)
        }
        .padding(.horizontal, 32)
    }

    private var groupsList: some View {
        VStack(spacing: 12) {
            ForEach(session.groups) { group in
                NavigationLink(value: OverviewDestination.group(group.id)) {
                    GroupRowView(session: session, group: group)
                }
                .buttonStyle(.plain)
            }
            if session.groups.isEmpty {
                Text("Belum ada grup. Grup mengumpulkan tab sejenis — misalnya semua tab urusan domain, atau semua tab GitHub — dalam satu wadah berwarna.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, 12)
            }
            Button {
                newGroupName = ""
                newGroupColor = BrowserTabGroup.presetColors[0]
                showingNewGroup = true
            } label: {
                Label("Buat grup baru", systemImage: "folder.badge.plus")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
        }
    }

    private var bottomBar: some View {
        HStack {
            overviewBottomButton(icon: "sparkles", label: "Minta AI") { onAskAI() }
            Spacer()
            overviewBottomButton(icon: "plus.circle", label: "Tab Baru") {
                session.newTab(isIncognito: session.overviewMode == .privateTabs)
                dismiss()
            }
            Spacer()
            overviewBottomButton(icon: "square.grid.2x2", label: "Semua Tab", badge: "\(session.tabs.count)") {
                session.overviewMode = .tabs
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 12)
        .mjrGlassCapsule()
        .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
        .padding(.horizontal, 16).padding(.bottom, 12)
    }

    private func overviewBottomButton(icon: String, label: String, badge: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: icon).font(.title3)
                    if let badge {
                        Text(badge)
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Color(.secondarySystemBackground), in: Capsule())
                            .offset(x: 10, y: -6)
                    }
                }
                Text(label).font(.caption)
            }
        }
        .buttonStyle(.plain)
    }

    private var newGroupSheet: some View {
        NavigationStack {
            Form {
                TextField("Nama grup", text: $newGroupName)
                Section("Warna") {
                    HStack(spacing: 14) {
                        ForEach(BrowserTabGroup.presetColors, id: \.self) { hex in
                            Button { newGroupColor = hex } label: {
                                Circle().fill(Color(hex: hex)).frame(width: 32, height: 32)
                                    .overlay {
                                        if newGroupColor == hex {
                                            Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.white)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Text("Grup dibuat kosong — tambah tab dari menu tahan-lama di kartu tab, atau dari halaman grup.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .navigationTitle("Grup baru")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Batal") { showingNewGroup = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Buat") {
                        guard !newGroupName.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                        _ = session.createGroup(name: newGroupName, colorHex: newGroupColor)
                        showingNewGroup = false
                    }
                }
            }
        }
    }
}

// MARK: - Tab card (snapshot preview + favicon + close)

struct TabCardView: View {
    @ObservedObject var session: BrowserSession
    var tab: BrowserTabState
    var highlighted: Bool = false
    var onSelect: () -> Void

    var body: some View {
        // A real Button, not onTapGesture: the card also carries
        // onDrag/onDrop (from the grid) and a context menu, and in
        // that gesture arena taps only landed sometimes — the user
        // had to tap level with the close button. Buttons win their
        // own area reliably; the close button inside keeps priority
        // in its own frame.
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let img = session.thumbnails[tab.id] {
                            Image(uiImage: img).resizable().scaledToFill()
                        } else {
                            ZStack {
                                LinearGradient(colors: [Color(.secondarySystemBackground), Color(.systemBackground)], startPoint: .top, endPoint: .bottom)
                                Image(systemName: "globe").font(.largeTitle).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(height: 118)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    Button {
                        let wasLast = session.tabs.count <= 1
                        session.closeTab(tab.id)
                        if wasLast { onSelect() }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.bold))
                            .frame(width: 24, height: 24)
                            .mjrGlassDisc()
                    }
                    .padding(6)
                }
                HStack(spacing: 6) {
                    FaviconView(host: tab.host, size: 18, isPrivate: tab.isIncognito)
                    Text(tab.displayTitle).font(.subheadline).lineLimit(1)
                    if let g = session.group(of: tab) {
                        Circle().fill(g.color).frame(width: 8, height: 8)
                    }
                    if tab.isIncognito {
                        Image(systemName: "theatermasks.fill").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(tab.host.isEmpty ? "Tab baru" : tab.host)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(10)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.accentColor, lineWidth: highlighted ? 2.5 : 0))
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .contextMenu {
            Button { onSelect() } label: { Label("Buka tab", systemImage: "arrow.up.forward.app") }
            if let url = URL(string: tab.urlString), url.scheme != nil {
                Button { UIPasteboard.general.url = url } label: {
                    Label("Salin Link", systemImage: "link")
                }
            }
            if !session.groups.isEmpty {
                Menu("Tambah ke grup") {
                    ForEach(session.groups) { g in
                        Button(g.name) { session.setTabGroup(tab.id, groupID: g.id) }
                    }
                }
            }
            Button("Buat grup baru dari tab ini") {
                _ = session.createGroup(
                    name: tab.displayTitle,
                    colorHex: BrowserTabGroup.presetColors.randomElement() ?? 0x34C759,
                    tabIDs: [tab.id])
            }
            if tab.groupID != nil {
                Button("Keluarkan dari grup") { session.setTabGroup(tab.id, groupID: nil) }
            }
            Divider()
            Button(role: .destructive) {
                let wasLast = session.tabs.count <= 1
                session.closeTab(tab.id)
                if wasLast { onSelect() }
            } label: { Label("Tutup tab", systemImage: "xmark") }
        }
    }
}

/// Drop handling for tab cards and group folder cards in the tab
/// overview: dragging a tab onto another tab (or onto a group folder)
/// groups them. The drop target is highlighted while the drag hovers.
struct TabDropDelegate: DropDelegate {
    var targetID: UUID
    @Binding var dropTargetID: UUID?
    var onDropTab: (UUID) -> Void

    func dropEntered(info: DropInfo) { dropTargetID = targetID }
    func dropExited(info: DropInfo) { if dropTargetID == targetID { dropTargetID = nil } }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dropTargetID = nil
        guard let provider = info.itemProviders(for: [UTType.text]).first else { return false }
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let s = object as? String, let id = UUID(uuidString: s) else { return }
            DispatchQueue.main.async { onDropTab(id) }
        }
        return true
    }
}

/// A group shown as one folder card in the tab grid: favicon collage,
/// group name in its color, and member count. Tapping opens the group
/// detail; dropping a tab onto it adds the tab to the group.
struct GroupFolderCardView: View {
    @ObservedObject var session: BrowserSession
    var group: BrowserTabGroup
    var highlighted: Bool = false

    var members: [BrowserTabState] { session.tabs(in: group) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(group.color.opacity(0.18))
                    .frame(height: 118)
                if members.isEmpty {
                    Image(systemName: "folder.fill")
                        .font(.largeTitle)
                        .foregroundStyle(group.color)
                } else {
                    HStack(spacing: 10) {
                        ForEach(members.prefix(4)) { tab in
                            FaviconView(host: tab.host, size: 30, isPrivate: tab.isIncognito)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            HStack(spacing: 6) {
                Circle().fill(group.color).frame(width: 8, height: 8)
                Text(group.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer()
                Text("\(members.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }
            Text(members.isEmpty ? "Grup kosong" : members.map { $0.displayTitle }.joined(separator: ", "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(10)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.accentColor, lineWidth: highlighted ? 2.5 : 0))
        .contextMenu {
            Button(role: .destructive) {
                session.deleteGroup(group.id)
            } label: {
                Label("Hapus grup (tab tetap ada)", systemImage: "trash")
            }
        }
    }
}

// MARK: - Tab groups: list row & detail

struct GroupRowView: View {
    @ObservedObject var session: BrowserSession
    var group: BrowserTabGroup

    var members: [BrowserTabState] { session.tabs(in: group) }

    var body: some View {
        HStack(spacing: 12) {
            faviconCollage(size: 52)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(group.color).frame(width: 10, height: 10)
                    Text(group.name).font(.headline).lineLimit(1)
                }
                Text("Dibuat \(RelativeTime.ago(group.createdAt)) · \(members.count) tab")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
        }
        .padding(14)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    func faviconCollage(size: CGFloat) -> some View {
        let cell = size / 2 - 2
        let shown = Array(members.prefix(4))
        let extra = members.count - shown.count
        return VStack(spacing: 4) {
            HStack(spacing: 4) {
                collageCell(tab: shown.indices.contains(0) ? shown[0] : nil, cell: cell)
                if extra > 0 && shown.count == 4 {
                    Text("+\(extra)").font(.caption.weight(.bold))
                        .frame(width: cell, height: cell)
                        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 6))
                } else {
                    collageCell(tab: shown.indices.contains(1) ? shown[1] : nil, cell: cell)
                }
            }
            HStack(spacing: 4) {
                collageCell(tab: shown.indices.contains(2) ? shown[2] : nil, cell: cell)
                collageCell(tab: shown.indices.contains(3) ? shown[3] : nil, cell: cell)
            }
        }
        .padding(6)
        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    func collageCell(tab: BrowserTabState?, cell: CGFloat) -> some View {
        Group {
            if let tab {
                FaviconView(host: tab.host, size: cell * 0.7, isPrivate: tab.isIncognito)
            } else {
                Image(systemName: "globe").foregroundStyle(.secondary).font(.caption)
            }
        }
        .frame(width: cell, height: cell)
        .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct GroupDetailView: View {
    @ObservedObject var session: BrowserSession
    var groupID: UUID
    /// Selecting a tab must close the whole overview cover. This view's
    /// own dismiss() only pops the navigation stack back to the grid,
    /// which made taps on member cards look dead (select ran, but the
    /// cover stayed open). The overview root supplies this closure so
    /// selection dismisses the cover itself.
    var onSelectTab: (UUID) -> Void
    @Environment(\.dismiss) var dismiss
    @State private var showingRename = false
    @State private var showingAddTabs = false
    @State private var newTabAddress = ""
    @State private var renameName = ""
    @State private var renameColor = 0x34C759

    var group: BrowserTabGroup? { session.groups.first { $0.id == groupID } }

    var body: some View {
        if let group {
            ScrollView {
                VStack(spacing: 16) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 18)
                            .fill(group.color.opacity(0.22))
                            .frame(height: 120)
                        VStack(spacing: 8) {
                            HStack(spacing: 10) {
                                ForEach(session.tabs(in: group).prefix(5)) { tab in
                                    FaviconView(host: tab.host, size: 34, isPrivate: tab.isIncognito)
                                }
                                if session.tabs(in: group).count > 5 {
                                    Text("+\(session.tabs(in: group).count - 5)")
                                        .font(.headline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(group.name).font(.title2.weight(.bold)).lineLimit(1)
                            Text("Dibuat \(RelativeTime.ago(group.createdAt)) · \(session.tabs(in: group).count) tab")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        .padding()
                    }
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 14) {
                        ForEach(session.tabs(in: group)) { tab in
                            TabCardView(session: session, tab: tab) {
                                onSelectTab(tab.id)
                            }
                        }
                    }
                    if session.tabs(in: group).isEmpty {
                        Text("Grup ini masih kosong. Tambah tab dari tombol di bawah.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    Button { showingAddTabs = true } label: {
                        Label("Tambah tab ke grup", systemImage: "plus")
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    Button {
                        renameName = group.name
                        renameColor = group.colorHex
                        showingRename = true
                    } label: {
                        Label("Ganti nama & warna", systemImage: "pencil")
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    Button(role: .destructive) {
                        session.deleteGroup(group.id)
                        dismiss()
                    } label: {
                        Label("Hapus grup (tab tetap ada)", systemImage: "trash")
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
            }
            .navigationTitle(group.name)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showingRename) {
                NavigationStack {
                    Form {
                        TextField("Nama grup", text: $renameName)
                        Section("Warna") {
                            HStack(spacing: 14) {
                                ForEach(BrowserTabGroup.presetColors, id: \.self) { hex in
                                    Button { renameColor = hex } label: {
                                        Circle().fill(Color(hex: hex)).frame(width: 32, height: 32)
                                            .overlay {
                                                if renameColor == hex {
                                                    Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.white)
                                                }
                                            }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .navigationTitle("Ubah grup")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Batal") { showingRename = false } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Simpan") {
                                session.renameGroup(group.id, name: renameName, colorHex: renameColor)
                                showingRename = false
                            }
                            .disabled(renameName.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                }
            }
            .sheet(isPresented: $showingAddTabs) {
                NavigationStack {
                    List {
                        Section("Tab baru") {
                            TextField("Alamat web atau kata kunci…", text: $newTabAddress)
                                .autocapitalization(.none).autocorrectionDisabled()
                                .submitLabel(.go)
                                .onSubmit { createNewGroupTab() }
                            Button { createNewGroupTab() } label: {
                                Label(newTabAddress.trimmingCharacters(in: .whitespaces).isEmpty
                                      ? "Buat tab kosong & buka"
                                      : "Buat tab baru & buka", systemImage: "plus")
                            }
                            Text("Kosongkan alamatnya untuk tab kosong — alamatnya bisa diketik di address bar setelah tab dibuka.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Section("Tab yang sudah ada") {
                            ForEach(session.normalTabs.filter { $0.groupID == nil }) { tab in
                                Button { session.setTabGroup(tab.id, groupID: group.id) } label: {
                                    HStack {
                                        FaviconView(host: tab.host, size: 24, isPrivate: tab.isIncognito)
                                        VStack(alignment: .leading) {
                                            Text(tab.displayTitle).lineLimit(1)
                                            Text(tab.host).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                        Spacer()
                                        if tab.groupID == group.id {
                                            Image(systemName: "checkmark").foregroundStyle(.blue)
                                        }
                                    }
                                }
                            }
                            if session.normalTabs.filter({ $0.groupID == nil }).isEmpty {
                                Text("Tidak ada tab di luar grup. Pakai \"Tab baru\" di atas untuk memasukkan web baru.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .navigationTitle("Tambah tab")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Selesai") { showingAddTabs = false } } }
                }
            }
        } else {
            Text("Grup tidak ditemukan.").foregroundStyle(.secondary)
        }
    }

    /// Creates a new tab inside this group and opens it. An empty
    /// address makes a blank tab (the address is typed in the address
    /// bar afterwards); otherwise the text is resolved exactly like
    /// the address bar (URL, or a search with the user's engine).
    private func createNewGroupTab() {
        guard let group else { return }
        let trimmed = newTabAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = trimmed.isEmpty ? nil : resolveAddressInput(trimmed, engine: session.latestSettings.searchEngine)
        let id = session.newTabInGroup(url: url, groupID: group.id)
        newTabAddress = ""
        showingAddTabs = false
        onSelectTab(id)
    }
}

// MARK: - Inactive tabs (unused for 21+ days)

struct InactiveTabsView: View {
    @ObservedObject var session: BrowserSession
    /// Same cover-dismiss rule as GroupDetailView: this view is pushed
    /// onto the overview stack, so its own dismiss() would only pop.
    var onSelectTab: (UUID) -> Void

    var body: some View {
        List {
            Section {
                ForEach(session.inactiveTabs) { tab in
                    Button {
                        onSelectTab(tab.id)
                    } label: {
                        HStack(spacing: 10) {
                            FaviconView(host: tab.host, size: 26, isPrivate: tab.isIncognito)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tab.displayTitle).lineLimit(1)
                                Text("Terakhir dibuka \(RelativeTime.ago(tab.lastUsedAt))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if tab.isIncognito {
                                Image(systemName: "theatermasks.fill").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } footer: {
                Text("Tab yang tidak digunakan selama 21 hari dikumpulkan di sini. Buka lagi untuk mengaktifkannya, atau tutup semuanya untuk bersih-bersih.")
            }
            Section {
                Button(role: .destructive) {
                    for tab in session.inactiveTabs { session.closeTab(tab.id) }
                } label: {
                    Text("Tutup semua tab tidak aktif (\(session.inactiveTabs.count))")
                }
            }
        }
        .navigationTitle("Tab tidak aktif")
    }
}

// MARK: - AdBlock panel (built-in + custom together, allowlist wins)

/// UIKit document picker with an explicit delegate. The SwiftUI
/// `.fileImporter` wrapper silently dropped selections when presented
/// from the settings sheet: taps on a file did nothing at all, even
/// with [.item] content types. Presenting the picker directly from
/// the top view controller sidesteps the wrapper entirely.
private final class ScriptPickerPresenter: NSObject, UIDocumentPickerDelegate {
    private var onPick: ((Result<[URL], Error>) -> Void)?

    func present(onPick: @escaping (Result<[URL], Error>) -> Void) {
        self.onPick = onPick
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        Self.topViewController()?.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let pick = onPick
        onPick = nil
        controller.dismiss(animated: true)
        pick?(.success(urls))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onPick = nil
        controller.dismiss(animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) else { return nil }
        var top = window.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

/// Document pickers for WebExtension import: a .zip/.crx file (copied
/// in, like .js imports) or an unpacked folder (read in place under
/// its security scope). SwiftUI .fileImporter drops selections from
/// sheets, so UIKit presentation is used here too.
private final class ExtensionImportPresenter: NSObject, UIDocumentPickerDelegate {
    private var onPick: ((Result<[URL], Error>) -> Void)?

    func presentFile(onPick: @escaping (Result<[URL], Error>) -> Void) {
        self.onPick = onPick
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        Self.topViewController()?.present(picker, animated: true)
    }

    func presentFolder(onPick: @escaping (Result<[URL], Error>) -> Void) {
        self.onPick = onPick
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        Self.topViewController()?.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let pick = onPick
        onPick = nil
        controller.dismiss(animated: true)
        pick?(.success(urls))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onPick = nil
        controller.dismiss(animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) else { return nil }
        var top = window.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

/// AdBlock & extensions settings, vertical scrolling form grouped by
/// function (like the original panel). Every change saves immediately;
/// anything needing text opens a small editor sheet.
struct AdBlockPanelView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    @State private var editor: PanelEditor?
    @State private var showingExtensions = false
    @State private var showingNewExtension = false
    @State private var showingAIKeyEditor = false
    @State private var editingExtension: BrowserExtension?
    @State private var pickerPresenter = ScriptPickerPresenter()
    @State private var extImportPresenter = ExtensionImportPresenter()
    @State private var scriptImportResult: String?

    private enum PanelEditor: Identifiable {
        case block, allow, exceptions, freeze, compat, homePage, aiModel
        var id: Self { self }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Perlindungan") {
                    // Dropdown, not a tap-to-cycle row: the level is
                    // picked directly (Mati / Standar / Ketat).
                    Picker("Pelacakan", selection: Binding(
                        get: {
                            let current = store.browserSettings.trackingProtection
                            return ["off", "standard", "strict"].contains(current) ? current : "standard"
                        },
                        set: {
                            store.browserSettings.trackingProtection = $0
                            store.saveBrowserSettings()
                        }
                    )) {
                        Text("Mati").tag("off")
                        Text("Standar").tag("standard")
                        Text("Ketat").tag("strict")
                    }
                    .pickerStyle(.menu)
                    Toggle("Hanya HTTPS", isOn: binding(\.httpsOnly))
                    editorRow(title: "Pengecualian", detail: countDetail(store.browserSettings.siteExceptions.count, "situs")) { editor = .exceptions }
                }
                Section("AdBlock") {
                    Toggle("AdBlock Ghostery", isOn: binding(\.adBlockEnabled))
                    Toggle("AdBlock kustom", isOn: binding(\.customAdBlockEnabled))
                    editorRow(title: "Allowlist", detail: countDetail(store.browserSettings.customAllowFilters.count, "entri")) { editor = .allow }
                    editorRow(title: "Filter kustom", detail: countDetail(store.browserSettings.customBlockFilters.count, "filter")) { editor = .block }
                }
                Section("Ekstensi") {
                    // Gallery Unlock on/off, front and centre: the
                    // toggle used to live only inside the extensions
                    // sheet, and flipping it reloaded the page (wiping
                    // the inspection form). This one applies without
                    // a reload; it takes effect on the next page load.
                    if store.browserSettings.extensions.contains(where: { $0.name == "Gallery Unlock (Pick File)" }) {
                        Toggle("Buka galeri saat pilih foto", isOn: galleryUnlockBinding)
                        Text("Halaman inspection (10.128.4.218) selalu aktif otomatis. Switch ini mengaktifkan pilih dari galeri di web lain. Berlaku saat halaman dimuat ulang; halaman yang sedang dibuka tidak dimuat ulang otomatis, jadi isian form aman.")
                            .font(.caption).foregroundStyle(.secondary)
                        Toggle("Kompres foto sebelum dikirim", isOn: galleryCompressBinding)
                        Text("Halaman inspection (10.128.4.218) selalu dikompres otomatis. Di web lain, foto diperkecil jadi JPEG (±1600px) hanya kalau switch ini nyala. Data lokasi di foto ikut hilang saat dikompres.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button { showingExtensions = true } label: {
                        HStack { Text("Ekstensi"); Spacer(); Text(extensionsDetail).foregroundStyle(.secondary) }
                    }
                    .buttonStyle(.plain)
                    Button { showingExtensions = true; showingNewExtension = true } label: {
                        HStack { Text("Tambah ekstensi"); Spacer(); Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
                    }
                    .buttonStyle(.plain)
                    Button { pickerPresenter.present { importScript(from: $0) } } label: {
                        HStack { Text("Impor file .js"); Spacer(); Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
                    }
                    .buttonStyle(.plain)
                }
                Section("AI") {
                    cycleRow(title: "Minta AI", value: store.browserSettings.aiProvider) { cycleAIProvider() }
                    Button { showingAIKeyEditor = true } label: {
                        HStack {
                            Text("API Key")
                            Spacer()
                            Text(aiKeyLabel).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(currentAIProvider == .meta)
                    editorRow(title: "Model AI", detail: aiModelLabel) { editor = .aiModel }
                }
                Section("Browser") {
                    cycleRow(title: "Mesin cari", value: store.browserSettings.searchEngine) { cycleSearchEngine() }
                    cycleRow(title: "User Agent", value: uaShortLabel) { cycleUserAgent() }
                    editorRow(title: "Beranda", detail: homeHostLabel) { editor = .homePage }
                }
                Section("Media") {
                    Toggle("Background playback", isOn: binding(\.backgroundPlayback))
                    Toggle("Picture in Picture", isOn: binding(\.pictureInPicture))
                }
                Section("Lewati Timer") {
                    Toggle("Lewati timer", isOn: binding(\.skipTimers))
                    NavigationLink {
                        TimerBypassMenuView()
                    } label: {
                        HStack {
                            Text("Mode & auto-klik Get Link")
                            Spacer()
                            Text(store.browserSettings.timerBypassMode.title)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.browserSettings.skipTimers)
                }
                Section("Konten") {
                    Toggle("Blokir popup", isOn: binding(\.blockPopups))
                    Toggle("Pratinjau link", isOn: binding(\.linkPreview))
                    Toggle("Deteksi alamat", isOn: binding(\.detectAddresses))
                    Toggle("Web Inspector", isOn: binding(\.webInspector))
                    Toggle("Tanpa redirect", isOn: binding(\.noRedirects))
                }
                Section("Situs ini") {
                    editorRow(title: "Freeze timer", detail: countDetail(store.browserSettings.freezeTimerHosts.count, "situs")) { editor = .freeze }
                    editorRow(title: "Mode kompatibilitas", detail: countDetail(store.browserSettings.drmCompatHosts.count, "situs")) { editor = .compat }
                }
            }
            .navigationTitle("AdBlock & Ekstensi")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Selesai") { dismiss() } } }
        }
        .sheet(item: $editor) { PanelEditorSheet(editor: $0) }
        .sheet(isPresented: $showingAIKeyEditor) { AIKeyEditorView(provider: currentAIProvider) }
        .sheet(isPresented: $showingExtensions) { extensionsSheet }
    }

    // MARK: - Rows

    private func cycleRow(title: String, value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack { Text(title); Spacer(); Text(value).foregroundStyle(.secondary) }
        }
        .buttonStyle(.plain)
    }

    private func editorRow(title: String, detail: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if let detail { Text(detail).foregroundStyle(.secondary) }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(.plain)
    }

    private var extensionsDetail: String {
        let s = store.browserSettings
        if s.extensions.isEmpty { return "Tidak ada" }
        let active = s.extensions.filter(\.enabled).count
        return "\(s.extensions.count) script, \(active) aktif"
    }

    // MARK: - Helpers

    private func binding(_ keyPath: WritableKeyPath<BrowserSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { store.browserSettings[keyPath: keyPath] },
            set: { store.browserSettings[keyPath: keyPath] = $0; store.saveBrowserSettings() }
        )
    }

    /// On/off for the Gallery Unlock builtin without reloading the
    /// open page: the BrowserView settings watcher reloads on every
    /// change, so set skipNextReload first (the zoom buttons use the
    /// same flag) and re-apply the scripts manually. The prototype
    /// patch cannot be removed from a loaded page, so the new state
    /// applies on the next load — the hint under the toggle says so.
    private var galleryUnlockBinding: Binding<Bool> {
        Binding(
            get: { store.browserSettings.galleryUnlockAllSites },
            set: { newValue in
                store.browserSession?.skipNextReload = true
                store.setGalleryUnlockAllSites(newValue)
                if let session = store.browserSession {
                    session.applyRulesAndScripts(settings: store.browserSettings)
                }
            }
        )
    }

    /// Same no-reload pattern as the Gallery Unlock toggle: the new
    /// bundle applies on the next page load, so the open form is safe.
    private var galleryCompressBinding: Binding<Bool> {
        Binding(
            get: { store.browserSettings.galleryUnlockCompress },
            set: { newValue in
                store.browserSession?.skipNextReload = true
                store.setGalleryUnlockCompress(newValue)
                if let session = store.browserSession {
                    session.applyRulesAndScripts(settings: store.browserSettings)
                }
            }
        )
    }

    private func countDetail(_ count: Int, _ noun: String) -> String? {
        count > 0 ? "\(count) \(noun)" : nil
    }

    private func cycleSearchEngine() {
        let all = SearchEngine.all
        let current = all.firstIndex(of: store.browserSettings.searchEngine) ?? 0
        store.browserSettings.searchEngine = all[(current + 1) % all.count]
        store.saveBrowserSettings()
    }

    private var uaShortLabel: String {
        switch UserAgentPreset(rawValue: store.browserSettings.userAgentPreset) {
        case .iphone: return "Safari iPhone"
        case .ipad: return "Safari iPad"
        case .mac: return "Safari Mac"
        case .chromeWindows: return "Chrome Windows"
        case .chromeAndroid: return "Chrome Android"
        case .firefoxWindows: return "Firefox Windows"
        default: return "Default"
        }
    }

    private func cycleUserAgent() {
        let all = UserAgentPreset.allCases
        let current = all.firstIndex(where: { $0.rawValue == store.browserSettings.userAgentPreset }) ?? 0
        store.browserSettings.userAgentPreset = all[(current + 1) % all.count].rawValue
        store.saveBrowserSettings()
    }

    private func cycleAIProvider() {
        let all = AIProvider.allCases
        let current = all.firstIndex(where: { $0.rawValue == store.browserSettings.aiProvider }) ?? 0
        store.browserSettings.aiProvider = all[(current + 1) % all.count].rawValue
        store.saveBrowserSettings()
    }

    private var aiModelLabel: String {
        let model = store.browserSettings.aiModels[store.browserSettings.aiProvider] ?? ""
        return model.isEmpty ? "Default" : model
    }

    private var currentAIProvider: AIProvider {
        AIProvider(rawValue: store.browserSettings.aiProvider) ?? .gemini
    }

    private var aiKeyLabel: String {
        let provider = currentAIProvider
        if provider == .meta { return "Tidak perlu kunci" }
        let saved = KeychainHelper.load(account: provider.rawValue) ?? ""
        return saved.isEmpty ? "Belum diisi" : "Tersimpan"
    }

    private var homeHostLabel: String {
        URL(string: store.browserSettings.homePage)?.host ?? store.browserSettings.homePage
    }

    // MARK: - Extensions editor (same list as the old panel, in its own sheet)

    /// Binding satu ekstensi berdasarkan id-nya (stabil): binding
    /// berbasis indeks (`$array[i]`) menjebak — ForEach yang
    /// diidentifikasi indeks + binding indeks membuat baris yang
    /// masih hidup mengevaluasi indeks basi begitu elemen dihapus,
    /// dan app force-close setiap kali ekstensi dihapus (1 Des
    /// 2026). Baris di bawah mengiterasi NILAI yang difilter dan
    /// mengikat lewat id, jadi penghapusan tidak pernah membuat
    /// indeks basi. Get/set yang kehilangan elemennya tidak
    /// melakukan apa-apa (barisnya sedang dihapus).
    private func extensionBinding(for id: UUID) -> Binding<BrowserExtension> {
        Binding(
            get: { store.browserSettings.extensions.first(where: { $0.id == id }) ?? BrowserExtension(name: "", source: "", enabled: false) },
            set: { updated in
                if let idx = store.browserSettings.extensions.firstIndex(where: { $0.id == id }) {
                    store.browserSettings.extensions[idx] = updated
                }
            }
        )
    }

    private var extensionsSheet: some View {
        NavigationStack {
            Form {
                if store.browserSettings.extensions.contains(where: { $0.builtin }) {
                    Section("Bawaan") {
                        ForEach(store.browserSettings.extensions.filter { $0.builtin }) { ext in
                            Toggle(ext.name, isOn: extensionBinding(for: ext.id).enabled)
                        }
                    }
                }
                Section("Ekstensi saya") {
                    ForEach(store.browserSettings.extensions.filter { !$0.builtin }) { ext in
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle(ext.name, isOn: extensionBinding(for: ext.id).enabled)
                            if !ext.matches.isEmpty {
                                Text("Hanya: " + ext.matches.joined(separator: ", "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            if ext.imported {
                                Text("Diimpor dari ekstensi WebExtension (Chrome/Firefox).")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            HStack(spacing: 8) {
                                Picker("Jalankan", selection: extensionBinding(for: ext.id).atDocumentStart) {
                                    Text("Akhir dokumen").tag(false)
                                    Text("Awal dokumen").tag(true)
                                }
                                .pickerStyle(.segmented)
                                Button("Ubah") { editingExtension = ext }
                                    .font(.subheadline)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onDelete { offsets in
                        let customs = store.browserSettings.extensions.filter { !$0.builtin }
                        let removed = offsets.map { customs[$0] }
                        let removedImportedIDs = removed.compactMap { $0.imported ? $0.importedExtId : nil }
                        let removedIDs = Set(removed.map { $0.id })
                        store.browserSettings.extensions.removeAll { removedIDs.contains($0.id) }
                        // An imported extension's files go away once no
                        // record references its install folder anymore.
                        for extId in Set(removedImportedIDs) where !extId.isEmpty {
                            if !store.browserSettings.extensions.contains(where: { $0.importedExtId == extId }) {
                                WebExtensionImporter.removeInstallDir(for: extId)
                            }
                        }
                        store.saveBrowserSettings()
                    }
                    Button("Tambah ekstensi…") { showingNewExtension = true }
                    Button("Impor file .js…") { pickerPresenter.present { importScript(from: $0) } }
                    Button("Impor ekstensi (.zip/.crx)…") { extImportPresenter.presentFile { importWebExtensionArchive(from: $0) } }
                    Button("Impor folder ekstensi…") { extImportPresenter.presentFolder { importWebExtensionFolder(from: $0) } }
                    if let scriptImportResult {
                        Text(scriptImportResult).font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Userscript jalan di dalam browser ini saja, tidak bisa melihat aplikasi lain.").font(.caption).foregroundStyle(.secondary)
                    Text("Ekstensi yang diimpor: content script + CSS + aturan declarativeNetRequest saja. Background/service worker, popup, dan chrome.tabs tidak didukung.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Ekstensi")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { EditButton() }
                ToolbarItem(placement: .confirmationAction) { Button("Selesai") { store.saveBrowserSettings(); dismiss() } }
            }
            .sheet(isPresented: $showingNewExtension) { NewExtensionView() }
            .sheet(item: $editingExtension) { ext in EditExtensionView(ext: ext) }
        }
    }

    // MARK: - One small editor sheet for every list / text setting

    private struct PanelEditorSheet: View {
        @EnvironmentObject var store: DownloadStore
        @Environment(\.dismiss) var dismiss
        let editor: PanelEditor
        @State private var text = ""

        var body: some View {
            NavigationStack {
                Form {
                    if editor == .homePage || editor == .aiModel {
                        TextField(editor == .homePage ? "Alamat beranda" : "Model", text: $text)
                            .autocapitalization(.none).autocorrectionDisabled()
                    } else {
                        TextEditor(text: $text).frame(minHeight: 120)
                    }
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                }
                .navigationTitle(title)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Batal") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Simpan") { save(); dismiss() } }
                }
                .onAppear { text = initialText }
            }
        }

        private var title: String {
            switch editor {
            case .block: return "Filter kustom"
            case .allow: return "Allowlist"
            case .exceptions: return "Pengecualian situs"
            case .freeze: return "Freeze timer"
            case .compat: return "Mode kompatibilitas"
            case .homePage: return "Beranda"
            case .aiModel: return "Model AI"
            }
        }

        private var hint: String {
            switch editor {
            case .block: return "Satu filter per baris: ||ads.example.com · *.adnxs.com · *banner* · /regex/ — baris ! / # diabaikan."
            case .allow: return "Satu per baris — tidak pernah diblokir, mengalahkan AdBlock."
            case .exceptions: return "Satu host per baris — perlindungan dimatikan untuk situs itu saja."
            case .freeze: return "Satu host per baris — timer halaman dibekukan total di situs itu."
            case .compat: return "Satu host per baris — AdBlock, userscript & UA desktop dimatikan di situs itu."
            case .homePage: return "Alamat halaman beranda."
            case .aiModel: return "Model untuk provider AI yang sedang dipilih. API key diisi di baris API Key (tersimpan di Keychain)."
            }
        }

        private var initialText: String {
            let s = store.browserSettings
            switch editor {
            case .block: return s.customBlockFilters.joined(separator: "\n")
            case .allow: return s.customAllowFilters.joined(separator: "\n")
            case .exceptions: return s.siteExceptions.joined(separator: "\n")
            case .freeze: return s.freezeTimerHosts.joined(separator: "\n")
            case .compat: return s.drmCompatHosts.joined(separator: "\n")
            case .homePage: return s.homePage
            case .aiModel: return s.aiModels[s.aiProvider] ?? ""
            }
        }

        private func save() {
            let lines = text.components(separatedBy: .newlines)
            switch editor {
            case .block:
                store.browserSettings.customBlockFilters = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            case .allow:
                store.browserSettings.customAllowFilters = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            case .exceptions:
                store.browserSettings.siteExceptions = lines.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
            case .freeze:
                store.browserSettings.freezeTimerHosts = lines.map { BrowserSession.cleanHostEntry($0) }.filter { !$0.isEmpty }
            case .compat:
                store.browserSettings.drmCompatHosts = lines.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
            case .homePage:
                store.browserSettings.homePage = text
            case .aiModel:
                store.browserSettings.aiModels[store.browserSettings.aiProvider] = text
            }
            store.saveBrowserSettings()
        }
    }

    private func importScript(from result: Result<[URL], Error>) {
        guard let url = try? result.get().first else { return }
        // startAccessingSecurityScopedResource returns false for URLs
        // that need no security scope (plain on-device files). The old
        // code treated that as "cannot open" and rejected the import.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let source = BrowserExtension.decodeScript(data),
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            scriptImportResult = "File kosong atau bukan teks."
            return
        }
        scriptImportResult = store.importUserscript(source: source, fileName: url.lastPathComponent)
    }

    private func importWebExtensionArchive(from result: Result<[URL], Error>) {
        guard let url = try? result.get().first else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            scriptImportResult = "File kosong atau tidak bisa dibaca."
            return
        }
        do {
            let records = try WebExtensionImporter.importArchive(data: data, source: "webext")
            store.browserSettings.extensions.append(contentsOf: records)
            store.saveBrowserSettings()
            scriptImportResult = "\"\(records[0].name)\" diimpor (\(records.count) entri)."
        } catch {
            scriptImportResult = "Gagal impor: \(error.localizedDescription)"
        }
    }

    private func importWebExtensionFolder(from result: Result<[URL], Error>) {
        guard let url = try? result.get().first else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let records = try WebExtensionImporter.importFolder(url, source: "webext")
            store.browserSettings.extensions.append(contentsOf: records)
            store.saveBrowserSettings()
            scriptImportResult = "\"\(records[0].name)\" diimpor (\(records.count) entri)."
        } catch {
            scriptImportResult = "Gagal impor: \(error.localizedDescription)"
        }
    }
}

/// Via-style "Site configuration": a master switch for this host plus
/// the CONTENT overrides (user agent, desktop mode, images, JavaScript).
/// Everything follows the global default until the switch is on and a
/// value is picked; Reset clears the host's overrides.
struct SiteConfigView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    let host: String

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text(host)
                        Spacer()
                        Toggle("", isOn: enabledBinding).labelsHidden()
                    }
                }
                Section("CONTENT") {
                    NavigationLink {
                        SiteOptionPicker(title: "User-Agent", options: uaOptions, selection: uaSelection)
                    } label: {
                        HStack { Text("User-Agent"); Spacer(); Text(uaValueLabel).foregroundStyle(.secondary) }
                    }
                    .disabled(!isEnabled)
                    NavigationLink {
                        SiteOptionPicker(title: "Desktop mode", options: [("default", "Default"), ("on", "On"), ("off", "Off")], selection: desktopSelection)
                    } label: {
                        HStack { Text("Desktop mode"); Spacer(); Text(desktopValueLabel).foregroundStyle(.secondary) }
                    }
                    .disabled(!isEnabled)
                    NavigationLink {
                        SiteOptionPicker(title: "Images", options: [("default", "Default"), ("allowed", "Allowed"), ("blocked", "Blocked")], selection: imagesSelection)
                    } label: {
                        HStack { Text("Images"); Spacer(); Text(imagesValueLabel).foregroundStyle(.secondary) }
                    }
                    .disabled(!isEnabled)
                    NavigationLink {
                        SiteOptionPicker(title: "JavaScript", options: [("default", "Default"), ("allowed", "Allowed"), ("blocked", "Blocked")], selection: javaScriptSelection)
                    } label: {
                        HStack { Text("JavaScript"); Spacer(); Text(javaScriptValueLabel).foregroundStyle(.secondary) }
                    }
                    .disabled(!isEnabled)
                }
                Section {
                    Button("Reset", role: .destructive) { reset() }
                        .disabled(!hasOverrides)
                }
            }
            .navigationTitle("Site configuration")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func bare(_ s: String) -> String {
        var h = BrowserSession.cleanHostEntry(s)
        if h.hasPrefix("www.") { h = String(h.dropFirst(4)) }
        return h
    }

    private func matchesBare(_ entry: String, _ host: String) -> Bool {
        let b = bare(entry), h = bare(host)
        return !b.isEmpty && (h == b || h.hasSuffix("." + b))
    }

    private var isEnabled: Bool { store.browserSettings.isSiteConfigEnabled(for: host) }

    private var enabledBinding: Binding<Bool> {
        Binding(get: { isEnabled }, set: { newValue in
            let key = BrowserSession.cleanHostEntry(host)
            var list = store.browserSettings.siteConfigEnabled
            list.removeAll { matchesBare($0, host) }
            if newValue { list.append(key) }
            store.browserSettings.siteConfigEnabled = list
            store.saveBrowserSettings()
        })
    }

    private var hasOverrides: Bool {
        isEnabled
            || store.browserSettings.siteUserAgent.keys.contains { matchesBare($0, host) }
            || store.browserSettings.siteDesktopMode.contains { matchesBare($0, host) }
            || store.browserSettings.siteImagesBlocked.contains { matchesBare($0, host) }
            || store.browserSettings.siteJavaScriptBlocked.contains { matchesBare($0, host) }
    }

    private func reset() {
        store.browserSettings.siteConfigEnabled = store.browserSettings.siteConfigEnabled.filter { !matchesBare($0, host) }
        store.browserSettings.siteUserAgent = store.browserSettings.siteUserAgent.filter { !matchesBare($0.key, host) }
        store.browserSettings.siteDesktopMode = store.browserSettings.siteDesktopMode.filter { !matchesBare($0, host) }
        store.browserSettings.siteImagesBlocked = store.browserSettings.siteImagesBlocked.filter { !matchesBare($0, host) }
        store.browserSettings.siteJavaScriptBlocked = store.browserSettings.siteJavaScriptBlocked.filter { !matchesBare($0, host) }
        store.saveBrowserSettings()
    }

    private func uaShortLabel(_ preset: UserAgentPreset) -> String {
        switch preset {
        case .iphone: return "Safari iPhone"
        case .ipad: return "Safari iPad"
        case .mac: return "Safari Mac"
        case .chromeWindows: return "Chrome Windows"
        case .chromeAndroid: return "Chrome Android"
        case .firefoxWindows: return "Firefox Windows"
        default: return "Default"
        }
    }

    private var globalUALabel: String {
        uaShortLabel(UserAgentPreset(rawValue: store.browserSettings.userAgentPreset) ?? .default)
    }

    private var uaOptions: [(id: String, label: String)] {
        [("default", "Default")] + UserAgentPreset.allCases.map { ($0.rawValue, uaShortLabel($0)) }
    }

    private var uaValueLabel: String {
        if isEnabled {
            for (key, raw) in store.browserSettings.siteUserAgent where matchesBare(key, host) {
                return uaShortLabel(UserAgentPreset(rawValue: raw) ?? .default)
            }
        }
        return "\(globalUALabel) (default)"
    }

    private var uaSelection: Binding<String> {
        Binding(get: {
            for (key, raw) in store.browserSettings.siteUserAgent where matchesBare(key, host) { return raw }
            return "default"
        }, set: { newValue in
            let key = BrowserSession.cleanHostEntry(host)
            store.browserSettings.siteUserAgent = store.browserSettings.siteUserAgent.filter { !matchesBare($0.key, host) }
            if newValue != "default" { store.browserSettings.siteUserAgent[key] = newValue }
            store.saveBrowserSettings()
        })
    }

    private var desktopValueLabel: String {
        store.browserSettings.isSiteDesktopMode(for: host) ? "On" : "Off (default)"
    }

    private var desktopSelection: Binding<String> {
        Binding(get: { store.browserSettings.isSiteDesktopMode(for: host) ? "on" : "default" }, set: { newValue in
            let key = BrowserSession.cleanHostEntry(host)
            var list = store.browserSettings.siteDesktopMode
            list.removeAll { matchesBare($0, host) }
            if newValue == "on" { list.append(key) }
            store.browserSettings.siteDesktopMode = list
            store.saveBrowserSettings()
        })
    }

    private var imagesValueLabel: String {
        store.browserSettings.areSiteImagesBlocked(for: host) ? "Blocked" : "Allowed (default)"
    }

    private var imagesSelection: Binding<String> {
        Binding(get: { store.browserSettings.areSiteImagesBlocked(for: host) ? "blocked" : "default" }, set: { newValue in
            let key = BrowserSession.cleanHostEntry(host)
            var list = store.browserSettings.siteImagesBlocked
            list.removeAll { matchesBare($0, host) }
            if newValue == "blocked" { list.append(key) }
            store.browserSettings.siteImagesBlocked = list
            store.saveBrowserSettings()
        })
    }

    private var javaScriptValueLabel: String {
        store.browserSettings.isSiteJavaScriptBlocked(for: host) ? "Blocked" : "Allowed (default)"
    }

    private var javaScriptSelection: Binding<String> {
        Binding(get: { store.browserSettings.isSiteJavaScriptBlocked(for: host) ? "blocked" : "default" }, set: { newValue in
            let key = BrowserSession.cleanHostEntry(host)
            var list = store.browserSettings.siteJavaScriptBlocked
            list.removeAll { matchesBare($0, host) }
            if newValue == "blocked" { list.append(key) }
            store.browserSettings.siteJavaScriptBlocked = list
            store.saveBrowserSettings()
        })
    }
}

private struct SiteOptionPicker: View {
    let title: String
    let options: [(id: String, label: String)]
    @Binding var selection: String

    var body: some View {
        List {
            ForEach(options, id: \.id) { option in
                Button {
                    selection = option.id
                } label: {
                    HStack {
                        Text(option.label)
                        Spacer()
                        if selection == option.id {
                            Image(systemName: "checkmark").foregroundStyle(.blue)
                        }
                    }
                }
                .foregroundStyle(.primary)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The current site's cookies (Via's "View cookies"): name, domain, value
/// and expiry, with swipe-to-delete. Only this host's cookies are shown.
struct CookiesView: View {
    @Environment(\.dismiss) var dismiss
    let dataStore: WKWebsiteDataStore
    let host: String
    @State private var cookies: [HTTPCookie] = []

    var body: some View {
        NavigationStack {
            List {
                if cookies.isEmpty {
                    Text("Tidak ada cookie untuk situs ini.")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(cookies.enumerated()), id: \.offset) { _, cookie in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cookie.name).font(.headline)
                        Text(cookie.domain).font(.subheadline).foregroundStyle(.secondary)
                        if !cookie.value.isEmpty {
                            Text(cookie.value).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        if let expires = cookie.expiresDate {
                            Text("Berlaku sampai \(expires.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete(perform: delete)
            }
            .navigationTitle("Cookie")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Selesai") { dismiss() } } }
            .task { load() }
        }
    }

    private func load() {
        dataStore.httpCookieStore.getAllCookies { list in
            let h = BrowserSession.cleanHostEntry(host)
            cookies = list.filter { cookie in
                var d = cookie.domain.lowercased()
                if d.hasPrefix(".") { d = String(d.dropFirst()) }
                return !d.isEmpty && (h == d || h.hasSuffix("." + d))
            }.sorted { ($0.domain, $0.name) < ($1.domain, $1.name) }
        }
    }

    private func delete(at offsets: IndexSet) {
        for index in offsets { dataStore.httpCookieStore.delete(cookies[index]) { } }
        cookies.remove(atOffsets: offsets)
    }
}

struct NewExtensionView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    @State private var source = ""
    @State private var atDocumentStart = false
    @State private var selectAllToken = 0
    var body: some View {
        NavigationStack {
            Form {
                TextField("Extension name", text: $name)
                CodeTextEditor(text: $source, selectAllToken: selectAllToken).frame(minHeight: 160)
                HStack {
                    Button("Pilih Semua") { selectAllToken += 1 }
                    Spacer()
                    Button("Hapus Semua", role: .destructive) { source = "" }
                }
                .font(.subheadline)
                Picker("Jalankan", selection: $atDocumentStart) {
                    Text("Akhir dokumen").tag(false)
                    Text("Awal dokumen").tag(true)
                }
                .pickerStyle(.segmented)
                Text("Awal dokumen: script jalan sebelum halaman dimuat (misalnya memblokir sesuatu sejak awal). Akhir dokumen: script jalan setelah halaman selesai dimuat.").font(.caption).foregroundStyle(.secondary)
                Text("JavaScript that runs on every page. Keep it short and page-only — no network access beyond the page itself.").font(.caption).foregroundStyle(.secondary)
            }
            .navigationTitle("New extension")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        guard !source.isEmpty else { return }
                        // A pasted userscript carries its own header: honour
                        // its @name/@run-at/@match/@exclude instead of
                        // running it on every page. The typed name and the
                        // timing picker only fill gaps the header leaves.
                        let meta = BrowserExtension.userscriptMeta(source)
                        let finalName = name.isEmpty ? (meta.name ?? "Extension") : name
                        store.browserSettings.extensions.append(BrowserExtension(name: finalName, source: source, enabled: true, atDocumentStart: meta.hasRunAt ? meta.atStart : atDocumentStart, matches: meta.matches, excludes: meta.excludes))
                        store.saveBrowserSettings()
                        dismiss()
                    }
                }
            }
        }
    }
}

/// Code editor backed by UITextView instead of SwiftUI's TextEditor:
/// the standard edit menu (Potong, Salin, Ganti, Pilih Semua, ...) is
/// fully available, and the sheet can select all / clear the text
/// programmatically — SwiftUI's TextEditor exposes neither.
struct CodeTextEditor: UIViewRepresentable {
    @Binding var text: String
    var selectAllToken: Int

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        tv.isEditable = true
        tv.isSelectable = true
        tv.autocorrectionType = .no
        tv.autocapitalizationType = .none
        tv.spellCheckingType = .no
        tv.smartQuotesType = .no
        tv.smartDashesType = .no
        tv.smartInsertDeleteType = .no
        tv.backgroundColor = .clear
        tv.delegate = context.coordinator
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        if tv.text != text { tv.text = text }
        if context.coordinator.lastSelectAllToken != selectAllToken {
            context.coordinator.lastSelectAllToken = selectAllToken
            tv.becomeFirstResponder()
            tv.selectedRange = NSRange(location: 0, length: (tv.text as NSString).length)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        var lastSelectAllToken = 0
        init(text: Binding<String>) { self.text = text }
        func textViewDidChange(_ textView: UITextView) { text.wrappedValue = textView.text }
    }
}

struct EditExtensionView: View {
    @EnvironmentObject var store: DownloadStore
    @Environment(\.dismiss) var dismiss
    var extensionID: UUID
    @State private var name: String
    @State private var source: String
    @State private var atDocumentStart: Bool
    @State private var showingDeleteConfirm = false
    @State private var selectAllToken = 0

    init(ext: BrowserExtension) {
        extensionID = ext.id
        _name = State(initialValue: ext.name)
        _source = State(initialValue: ext.source)
        _atDocumentStart = State(initialValue: ext.atDocumentStart)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Extension name", text: $name)
                CodeTextEditor(text: $source, selectAllToken: selectAllToken).frame(minHeight: 160)
                HStack {
                    Button("Pilih Semua") { selectAllToken += 1 }
                    Spacer()
                    Button("Hapus Semua", role: .destructive) { source = "" }
                }
                .font(.subheadline)
                Picker("Jalankan", selection: $atDocumentStart) {
                    Text("Akhir dokumen").tag(false)
                    Text("Awal dokumen").tag(true)
                }
                .pickerStyle(.segmented)
                Text("Awal dokumen: script jalan sebelum halaman dimuat. Akhir dokumen: script jalan setelah halaman selesai dimuat.").font(.caption).foregroundStyle(.secondary)
                Text("Header userscript di dalam kode (@name, @run-at, @match, @exclude) dibaca ulang saat disimpan — mengubahnya di sini mengubah halaman dan waktu jalan script-nya.").font(.caption).foregroundStyle(.secondary)
                Button("Hapus ekstensi", role: .destructive) { showingDeleteConfirm = true }
            }
            .navigationTitle("Ubah extension")
            .alert("Hapus ekstensi ini?", isPresented: $showingDeleteConfirm) {
                Button("Hapus", role: .destructive) {
                    // Dismiss dulu, hapus 0,5 dtk kemudian:
                    // menghapus dari dalam alert ini langsung membuat
                    // app force-close, dan menunda satu tick pun tidak
                    // cukup — sheet masih beranimasi menutup saat
                    // barisnya dihapus (1 Des 2026). Baris daftar kini
                    // juga diikat lewat id (bukan indeks), jadi
                    // penghapusan tidak pernah membuat indeks basi.
                    let id = extensionID
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        store.browserSettings.extensions.removeAll { $0.id == id }
                        store.saveBrowserSettings()
                    }
                }
                Button("Batal", role: .cancel) {}
            } message: {
                Text("Script \"\(name)\" akan dihapus dari daftar ekstensi.")
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Batal") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Simpan") {
                        guard !name.isEmpty, !source.isEmpty else { return }
                        if let idx = store.browserSettings.extensions.firstIndex(where: { $0.id == extensionID }) {
                            // Re-read the header: edits to @match/@exclude/
                            // @run-at inside the source take effect, so an
                            // imported script can be retargeted here. The
                            // timing picker only fills a missing @run-at.
                            let meta = BrowserExtension.userscriptMeta(source)
                            store.browserSettings.extensions[idx].name = name
                            store.browserSettings.extensions[idx].source = source
                            store.browserSettings.extensions[idx].atDocumentStart = meta.hasRunAt ? meta.atStart : atDocumentStart
                            store.browserSettings.extensions[idx].matches = meta.matches
                            store.browserSettings.extensions[idx].excludes = meta.excludes
                            store.saveBrowserSettings()
                        }
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Power browser (v1.0.99)

/// "Tangkap Semua": every downloadable item on the page + download-all.
private struct CaptureAllView: View {
    @ObservedObject var session: BrowserSession
    var pageURL: String
    @Environment(\.dismiss) private var dismiss
    @State private var media: [GrabbedMedia] = []
    @State private var images: [String] = []
    @State private var loading = true
    @State private var savedNote: String?
    @State private var downloadingIDs: Set<UUID> = []
    @State private var cookieHeader = ""

    var body: some View {
        NavigationStack {
            List {
                if loading { Text("Memindai halaman…").foregroundStyle(.secondary) }
                Section("Media (\(media.count))") {
                    ForEach(media) { m in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.label.isEmpty ? m.url : m.label).font(.caption).lineLimit(2)
                                Text(kindLabel(m.kind) + " · " + m.url).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button(downloadingIDs.contains(m.id) ? "…" : "Unduh") { download(m) }
                                .disabled(downloadingIDs.contains(m.id))
                                .font(.caption)
                        }
                    }
                    if !media.isEmpty {
                        Button("Unduh semua media") { downloadAllMedia() }.font(.caption)
                    }
                }
                Section("Gambar (\(images.count))") {
                    ForEach(images.prefix(100), id: \.self) { src in
                        Text(src).font(.caption2).lineLimit(1).textSelection(.enabled)
                    }
                    if !images.isEmpty {
                        Button("Unduh semua gambar (ZIP)") {
                            session.downloadAllImages { msg in savedNote = msg }
                        }
                        .font(.caption)
                    }
                }
                if let note = savedNote { Text(note).font(.caption).foregroundStyle(.green) }
            }
            .navigationTitle("Tangkap Semua")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
            .onAppear { scan() }
        }
    }

    private func kindLabel(_ kind: GrabbedMedia.Kind) -> String {
        switch kind {
        case .video: return "Video"
        case .playlist: return "HLS playlist"
        case .image: return "Gambar"
        case .audio: return "Audio"
        case .dash: return "DASH"
        case .youtube: return "YouTube"
        }
    }

    private func scan() {
        session.evaluateJS(MediaDetector.scanScript) { result, _ in
            let found = MediaDetector.parse(result, baseURL: URL(string: pageURL))
            DispatchQueue.main.async { self.media = found; self.loading = false }
        }
        session.evaluateJS("(function(){ var urls=[]; document.querySelectorAll('img').forEach(function(i){ if(i.currentSrc) urls.push(i.currentSrc); }); return JSON.stringify(urls); })();") { result, _ in
            guard let json = result as? String, let data = json.data(using: .utf8),
                  let raw = try? JSONSerialization.jsonObject(with: data) as? [String] else { return }
            DispatchQueue.main.async { self.images = Array(Set(raw)).sorted() }
        }
        if let webView = session.webViews[session.selectedID] {
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                DispatchQueue.main.async {
                    self.cookieHeader = cookies.map { $0.name + "=" + $0.value }.joined(separator: "; ")
                }
            }
        }
    }

    private func headers() -> [String: String] {
        cookieHeader.isEmpty ? [:] : ["Cookie": cookieHeader]
    }

    private func download(_ m: GrabbedMedia) {
        guard let url = URL(string: m.url) else { return }
        if m.kind == .youtube {
            UIPasteboard.general.string = DownloadScriptBuilder.scripts(for: m.url, headers: headers()).sh
            savedNote = "Script yt-dlp disalin — jalankan di terminal (YouTube tidak bisa curl langsung)."
            return
        }
        downloadingIDs.insert(m.id)
        Task {
            do {
                let saved: URL
                if m.url.lowercased().contains(".m3u8") || m.kind == .playlist {
                    saved = try await MediaEngine.saveHLS(playlistURL: url, headers: headers())
                } else {
                    saved = try await MediaEngine.saveDirect(url: url, headers: headers())
                }
                await MainActor.run { savedNote = "Tersimpan: " + saved.lastPathComponent; downloadingIDs.remove(m.id) }
            } catch {
                await MainActor.run { savedNote = "Gagal (" + m.url + "): " + error.localizedDescription; downloadingIDs.remove(m.id) }
            }
        }
    }

    private func downloadAllMedia() {
        Task {
            var done = 0
            for m in media where m.kind != .youtube {
                guard let url = URL(string: m.url) else { continue }
                do {
                    if m.url.lowercased().contains(".m3u8") || m.kind == .playlist {
                        _ = try await MediaEngine.saveHLS(playlistURL: url, headers: headers())
                    } else {
                        _ = try await MediaEngine.saveDirect(url: url, headers: headers())
                    }
                    done += 1
                } catch { continue }
            }
            await MainActor.run { savedNote = "Selesai: " + String(done) + " dari " + String(media.count) + " media tersimpan." }
        }
    }
}

/// "Lihat Source": raw page source + pretty JSON (v1.0.99, power item 6).
private struct ViewSourceView: View {
    @ObservedObject var session: BrowserSession
    @Environment(\.dismiss) private var dismiss
    @State private var source = ""
    @State private var loading = true
    @State private var shareURL: URL?
    @State private var showingShare = false

    private var isJSON: Bool {
        let t = source.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("{") || t.hasPrefix("[")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if loading {
                    ProgressView("Mengambil source…").padding()
                } else {
                    TextEditor(text: $source)
                        .font(.system(.caption, design: .monospaced))
                        .autocapitalization(.none)
                    HStack(spacing: 12) {
                        Button("Salin") { UIPasteboard.general.string = source }
                        Button("Simpan (.html)") {
                            let f = DateFormatter()
                            f.dateFormat = "yyyyMMdd-HHmm"
                            let url = DownloadStore.downloadsDirectory().appendingPathComponent("source-" + f.string(from: Date()) + ".html")
                            try? source.write(to: url, atomically: true, encoding: .utf8)
                            shareURL = url
                            showingShare = true
                        }
                        if isJSON {
                            Button("Rapikan JSON") {
                                if let data = source.data(using: .utf8),
                                   let obj = try? JSONSerialization.jsonObject(with: data),
                                   let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
                                   let text = String(data: pretty, encoding: .utf8) {
                                    source = text
                                }
                            }
                        }
                    }
                    .font(.caption)
                    .padding()
                }
            }
            .navigationTitle("Lihat Source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Selesai") { dismiss() } } }
            .sheet(isPresented: $showingShare) {
                if let u = shareURL { ShareLink(item: u) { Label("Bagikan source", systemImage: "square.and.arrow.up") } }
            }
            .onAppear { load() }
        }
    }

    private func load() {
        session.evaluateJS("(function(){ if (document.contentType.indexOf('json') !== -1) return document.body.innerText; return document.documentElement.outerHTML; })();") { result, _ in
            DispatchQueue.main.async {
                self.source = result as? String ?? "(tidak bisa membaca source)"
                self.loading = false
            }
        }
    }
}
