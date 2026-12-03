# Mister Download Manager — iOS

<p align="left">
  <a href="https://github.com/bangmujer/misterdownloadmanager-ios">
    <img src="https://upload.wikimedia.org/wikipedia/commons/9/91/Octicons-mark-github.svg" width="20" height="20" alt="GitHub logo">
    bangmujer/misterdownloadmanager-ios
  </a>
</p>

A native SwiftUI reimplementation of [anefzaoui/misterdownloadmanager](https://github.com/anefzaoui/misterdownloadmanager) (a GPL-3.0 Rust/egui download manager for Windows, Mac and Linux), scoped to what iOS sandboxing actually allows — plus a full in-app web browser and an AI tab. Five tabs: Downloads, Browser, AI, My Files and Tools. Built for iOS 16 and later.

This is a separate implementation of the same ideas. It is not affiliated with or endorsed by the original author.

## Install

Every green push to `main` publishes the same rolling file. Download it, then share it straight to TrollStore (Feather / ESign / AltStore also work). No signing identity is needed.

**[misterdownloadmanager-unsigned.ipa](https://github.com/bangmujer/misterdownloadmanager-ios/releases/download/latest/misterdownloadmanager-unsigned.ipa)**

The installed version is shown in Settings → About. If an older icon lingers in the app switcher after an update, restart the phone once.

## Downloads

- Segmented HTTP/HTTPS downloads (up to 60 connections per file, up to 5 files at once), resume from bytes already on disk, per-segment progress, speed limiting, automatic retry of dropped connections
- Smart filenames: the server's declared filename (the `Content-Disposition` header, including presigned/CDN URLs) wins over opaque URL ids, and token suffixes after the extension are stripped
- Add URL with a probe (size, resume support, MIME type, filename), referer, and checksum verification (MD5 / SHA1 / SHA256)
- Categories (Video, Music, Documents, Compressed, Programs, Images, Torrents, Other), search, queue / start-all / pause-all, and a scheduler window (it only gates downloads while the app is running — iOS cannot wake or shut down the phone)
- ZIP extraction (paths are validated before writing); downloaded files are visible in the Files app, and can be shared, previewed and renamed
- Debrid unrestricting (Real-Debrid, AllDebrid, Premiumize, TorBox, Mega-Debrid) with your own keys, kept in the device Keychain
- Torrent metadata (`.torrent` parsing, file list, trackers, peers) plus an experimental sequential single-file peer download — no DHT/uTP/UPnP and no background seeding (see Honest limits)
- Download cache management: shows temp-data size and clears orphaned `.part`/segment files from deleted or finished downloads, while keeping resume data for queued, paused and failed downloads
- Clipboard link detection (each link is offered once) and download notifications

## Browser

A WKWebView browser with a Safari-style floating glass navbar (back / address pill / tabs / ⋯ menu) over a Chrome-style tab system. The address pill shows just the host when idle and the full URL when tapped; page-load progress fills the pill itself. Typing in the pill shows matching suggestions from bookmarks and visited pages for every site, including bare host names (typing `github` finds github.com). Tapping empty space anywhere in the app (tabs, sheets, settings) hides the keyboard. The ⋯ menu is a Via-style bottom sheet: an icon grid grouped by function, with swipeable pages.

- **Tabs:** unlimited tabs, live snapshot previews, favicons, search filter, tab overview grid, tab groups (name + colour + favicon collage), incognito tabs with a non-persistent data store, and inactive tabs (unused for 21+ days). Open tabs are restored after the app restarts — they reload fresh; back/forward history and private tabs are not restored
- **Start page:** search box with voice search (on-device recognition first, network fallback), QR scan and Paste Link, favourites grid, and a privacy card with factual stats. Google is the default search engine (DuckDuckGo, Bing, Yahoo, Ecosia and Brave are available)
- **AdBlock:** Ghostery filter lists (EasyList + EasyPrivacy snapshot 22 Nov 2026, ~130k rules converted to Apple's content-blocker format) plus custom URL filters and an allowlist, with a per-site shield in the address pill. The shield opens a site popup (title, URL, reload, share) with View cookies, Site configuration and reader mode
- **Extensions:** userscripts fully work — your own scripts can be created, edited and deleted, imported from `.js` files (a `==UserScript==` block's `@name`, `@run-at` and `@match`/`@include`/`@exclude` patterns are respected), or imported from My Files and from the Files share sheet. Built-in extensions are still in beta: the built-ins (including Gallery Unlock, which opens the photo gallery instead of the camera on pick-file inputs) are locked to on/off only — they can never be edited, viewed or deleted. Full Chrome extension APIs cannot run on iOS
- **Lewati Timer:** menu baru di AdBlock & Ekstensi / Settings — 3 mode (Jam Virtual 50x, Resolver Agresif, Keduanya) untuk mempercepat countdown di halaman download. Alurnya: tap tombol Download Now (biasanya `javascript:void(0)`) → timer dilewati → tombol Get Link yang muncul diketuk sendiri; toggle auto-klik Get Link default mati dan bisa dihidupkan. Timer yang ditegakkan server dan verifikasi manusia (mis. Cloudflare) tidak bisa dilewati.
- **Download capture:** attachment responses, common file extensions and binary MIME types are intercepted straight into the download queue. Active downloads show a Live Activity in the Dynamic Island and on the Lock Screen (progress, speed, paused state). Downloads run on a shared background URLSession, so the system keeps them going while the app is in the background.
- **Media finder:** pages are scanned automatically for playable video, audio and images (toggleable in settings). The floating film button opens the results sheet: Facebook media (verified on device), Instagram and Threads media (not yet verified on device), unencrypted HLS, and DASH. YouTube rows are extracted and download (visionOS client, v1.0.77), video + audio merged into one .mp4 when the video is H.264 (v1.0.78) — see Known issues for the made-for-kids exception. Encrypted/DRM streams never appear and cannot be downloaded on iOS; signed CDN links expire quickly
- **Picture in Picture + background playback:** on YouTube the PiP pill sits just below the player's gear icon; on other sites it floats at the video's corner. A real tap on the page is what WebKit accepts as the PiP gesture. Background playback is toggleable
- **Terabox:** share links are resolved in-app (the file list shows), with honest error messages for region blocks, expired sessions and links that need verification in the browser. Putar streams the HLS playlist (/share/streaming, HMAC-signed, qualities 1080→720→480→360) and works on device. Unduh still fails: the download sign endpoint (`/api/home/info`) answers with the Terabox homepage HTML even on the phone, so the computed-sign path cannot run — see Known issues. In the Browser tab, Terabox share pages play inline in the web view (the page script builds the HLS URL itself and injects a native video player over the preview, no app needed). v1.0.89's first version of that script hung the page on load (unthrottled full-DOM scans on every mutation while the page was still mounting); v1.0.90 debounces the scans, hides instead of removing the app nags, waits until the page has finished loading, and caps failed share lookups. v1.0.91 also cleans the page: ads, recommendation sections and the upload tooltip are hidden by their classes, promo cards (referral, Premium 50% OFF, AI upsell, "Klien PC", the save-first toast, the QR tooltip) by their text, and app/Premium/upload modals by their text — the file list, player and the Unduh / Simpan Ke TeraBox buttons stay. v1.0.92 makes that cleanup work on EVERY site the Browser tab opens (Google ad slots, sponsored boxes, Taboola/Outbrain widgets, ad iframes, "Open in App" / "Get the App" nags, "Recommended for you" / "You may also like" sections, app/Premium modals); the Terabox inline video player stays Terabox-only, since each site has its own video system. SnapSave and fdown pages get their ad/popup layers cleaned up. v1.0.93 adds automatic stream detection on every other site: when a page shows a dead video preview (a box with a duration overlay and a poster, an app nag or a play label, but no working video) and the page itself already exposes a playable stream URL (an og:video / twitter:player:stream meta, or a .m3u8/.mp4 URL inside an inline script), a native video player is injected over the preview and falls through to the next URL if one fails; ad hosts are skipped. Honest limit: this cannot open login walls, DRM or paid subscriptions — Vidio needs a (free) account login and Maxstream locks all 118 of its live channels behind a paid VIP subscription (both checked live), so those streams still refuse guests no matter what the script does. v1.0.94 adds "Unduh Source Web" in the ⋯ menu: it saves the current page as a working offline copy — the live DOM as index.html plus every script, stylesheet, image and font the page uses (including the url(...) references inside CSS files), with all references rewritten to relative local paths — into a folder and a ZIP in Downloads. Limits: one page only (no crawling), at most 200 files / 100 MB total / 20 MB per file; video and audio are skipped (use "Cari video & media" for those); pages behind a login still need one. v1.0.95 adds "Rekam Forensik" in the ⋯ menu: while recording is on it logs every fetch/XHR (with the JS file and function that called it), every WebCrypto/CryptoJS HMAC (algorithm, key material when imported, the exact message signed), key imports and hashes, and it analyses each request — decoding JWTs (alg, exp, iss, sub), linking a `sign` parameter to the HMAC computation that produced it, and parsing .m3u8 playlists (variants, segments, token params) — plus a before/after diff of cookies, localStorage and sessionStorage. The timeline is filterable and exports as a JSON report to Downloads. Honest limit: it only sees what the page does in the user's own browser; a key that never passes through WebCrypto/CryptoJS (e.g. inside a WASM module) stays opaque v1.0.96 completes the forensics toolkit (all seven reverse-engineering tools): Copy as cURL from any DevTools network entry, Export HAR of the whole network log, a JS beautifier (brace-aware, strings/comments/regex copied verbatim — verified against minified jQuery) in DevTools and as a toggle in "Unduh Source Web", an API endpoint extractor in the forensics timeline (one tap sends an endpoint to the API Tester), a WebSocket frame logger (in and out, with the sender's stack), a storage exporter (cookies + local/session as JSON), and saving any network response body straight to Downloads. v1.0.97 makes forensics complete and per-website: recordings are separated by host (a website picker with counts), with a DOM & script trace (resource snapshot on record start + live MutationObserver), a cookie flow (Set-Cookie vs Cookie sent, per request), request replay (edit and re-send any recorded request), fingerprinting detection (canvas/WebGL/getBattery/fonts/audio), sendBeacon + EventSource logging, full-text search across the whole recording, baseline diff (endpoints/tokens/cookies/HMAC added or removed), an HTML report export, and an in-app "Cara kerja & alur ekspor" guide.
- **Feed ad hiding:** a built-in userscript (on/off in AdBlock & Extensions) hides sponsored posts in the web feeds of Facebook, Instagram, Threads, X, TikTok, YouTube (feed cards only — not in-player ads) and Reddit.. It only hides page elements; no domains are blocked. Label wording changes, so hiding is best-effort
- **DevTools (F12):** Console (page logs + JavaScript REPL), Elements (tap-to-inspect, computed style, full DOM), Network (navigation responses, live fetch/XHR, resource timing, headers and fetch/XHR bodies) and Storage (cookies, local/session storage, per-item delete). No JavaScript debugger, breakpoints, profiler or device emulation — WKWebView does not expose those
- **Password manager:** saved logins with autofill (Face ID required). Login metadata stays on the device; passwords live only in the Keychain. End-to-end autofill behaviour on device is still unverified — see Known issues
- **Privacy:** Enhanced Tracking Protection levels (Off / Standard / Strict), per-site exceptions, HTTPS-Only mode (local/LAN hosts are exempt), incognito tabs. DNS over HTTPS cannot be forced onto WKWebView from inside an app, and the Gecko engine cannot run on a non-jailbroken phone, so blocking runs through WebKit content rules + userscripts
- **Reader mode, translate, find in page, reading list:** clean article view with adjustable text size; in-place Google Translate (page text goes through Google's servers; reload restores the original); match count + next/previous; save pages for later
- **Gestures, zoom, print:** edge swipe for back/forward, pull-to-refresh and long-press reload for a hard reload — each toggleable. Per-site zoom (50–200%) is remembered per host. Printing uses WKWebView's print formatter (AirPrint / Save as PDF)
- **Per-site configuration:** a master switch plus User-Agent, Desktop mode, Images and JavaScript overrides per host, with Reset. Compatibility mode strips AdBlock rules, userscripts and the desktop user agent on DRM/video hosts so FairPlay keeps working
- **Keyboard shortcuts:** Cmd+T / R / L / F / D / W, Cmd+[ / ], zoom and print, from a hardware keyboard

## AI

Keys are entered in the app and stored only in the device Keychain — never in settings files. Cookie values are never sent to any AI model.

- Providers: Gemini, ChatGPT, Claude, Balitech, and any OpenAI-compatible custom endpoint (base URL + key). Model lists are read from the provider's own API when available, with unlimited custom model ids on top
- Ask AI about the open page, or chat in the AI tab with persisted sessions and projects, Markdown rendering, and per-message token usage when the provider reports it
- Attachments: photos, files, videos (key frames + a transcript of the first 90 seconds are analysed — no in-chat video playback; video understanding needs a provider that accepts image input, e.g. Gemini) and ZIP files (their text is extracted, capped per file and in total)
- Agent mode (OpenAI-shaped providers): 26 sandbox-scoped tools — page info, downloads, storage, API logs and more — with user confirmation before anything acts, and a hard cap of 5 rounds
- API Tester: inspect the app's own API traffic and re-send saved requests (secrets are redacted). Voice input uses iOS speech recognition

## My Files

A file browser limited to this app's own sandbox (Downloads / Documents / Library / Caches / tmp): folder navigation, sort, search, largest files, favourites, Get Info (size, dates, permissions, inode, SHA-256), and viewers/editors — syntax-coloured text, a plist editor that saves in the file's own binary/XML format, a paged hex viewer/editor, and a SQLite viewer with a SQL console, CSV export and integrity-checked save-back. Files can be duplicated, compressed to ZIP, moved (never overwriting) and imported.

Automatic backups before a delete or overwrite are off by default — deleting removes directly, and no backup folder is created. They can be turned back on from the Backups view, in which case deleted files can be restored from "Backups & Recently Deleted". Other apps' containers are not accessible from this sandbox, and nothing here attempts a sandbox escape.

## Tools

The Tools tab gathers 12 tools in one place, with search, sorting and category filters: Video Grabber, Terabox, Add Torrent (beta), Debrid, Remote Control, API Tester, DevTools, Diagnostic Log, AdBlock & Extensions, Passwords, File Sharing and Proxy & DNS. Each card opens only its own destination or settings section.

- **Settings** is a searchable hub (Download, Debrid, Proxy & DNS, Appearance & Language, Remote Control, Browser, About), with a version pill, an identity card and grouped sections. Each row drills into the same focused settings slice
- **WiFi file sharing:** share the Downloads folder over the local network with a QR code, using the same pairing token as Remote Control (401 without it). Foreground only, same Wi-Fi, no resume
- **Remote control (LAN):** plain HTTP on trusted Wi-Fi with a pairing token, while the app is in the foreground

Themes are System, Premium Dark and Premium Light; the browser chrome icons follow the theme (light on dark backgrounds, dark on light ones) instead of staying one fixed colour. The interface language can be switched without restarting (English, Indonesian, Arabic, French, German, Japanese).

## Known issues

Verified on a real device (iPhone 15, 30 November 2026). Nothing here is a guess — each item was seen in on-device logs or screenshots:

- **YouTube downloads — fixed in v1.0.77 (v1.0.76 was partial); merging in v1.0.78.** v1.0.76 switched the player request to the visionOS client, whose URLs Google Video serves without a token — verified in the lab (full-range 206). On a real phone, though, YouTube bot-gates the visionOS request for some videos (the fetch itself fails), so the app fell back to the iOS client and downloads still 403'd past the first chunks. v1.0.77 fixed the request half: it now carries the watch page's visitor ID, and downloads complete fully. The other half — the app's own Web PO-token attestation — still stalls at the runtime step on device (the BotGuard interpreter will not load in the hidden WebView, script-tag injection included); downloads do not need it while visionOS works, and the failure is now logged with its underlying error. Video + audio arrive as separate DASH tracks and are merged into one .mp4 automatically (AVFoundation passthrough, no re-encoding); at equal resolution the H.264 row is offered first because VP9/AV1 cannot be muxed into MP4 by AVFoundation — picking a VP9/AV1 row still downloads both tracks separately. Files already downloaded separately can be merged from the download's detail screen ("Gabung dengan audio"). Rows are de-duplicated by resolution — one row per resolution, the best variant first — and labelled with their codec ("YouTube 720p · H.264 · gabung"). ## Music & video player

A **Musik** entry inside Tools (Perkakas) is a Spotify-style music library that follows the app's theme (light / dark): it lists every downloaded song and video, found by an automatic scan of the Downloads folder (newest first; rescans when a download finishes, on pull-to-refresh, and from the "Pindai ulang" button — no manual importing). The Musik segment lists audio-only files (a downloaded song — pick a YouTube Audio row when downloading to get one); the Video segment lists videos for watching. Each row shows its own artwork (the file's embedded cover for audio, the first frame for a video). A big green play button plays all songs from the top. Tapping a song plays it in a Spotify-style player: a mini player bar above the tab bar (artwork, current track, play/pause, next, a thin progress line along the bottom edge, tap to expand) and a full now-playing sheet (big square artwork — the file's embedded cover, otherwise a placeholder — title/artist read from the file's own metadata when present, green seek bar with elapsed/total, shuffle, previous, a big play button, next, repeat off/all/one with active shuffle/repeat in Spotify green, and the queue under "Berikutnya"). Audio keeps playing in the background (the app declares the audio background mode). Tapping a video opens it in the native Apple player (AVPlayerViewController: system controls, AirPlay, picture-in-picture, its own Done button to close). A **Putar** button also appears in a completed download's detail view. Playable formats: audio MP3/M4A/AAC/FLAC/WAV, video MP4/MOV/M4V (AV1/VP9/WebM/MKV are not decodable by AVFoundation on iOS).

Only H.264 rows are shown: VP9/AV1 formats are hidden because iPhones cannot decode them in AVFoundation (an AV1 file downloads fine but will not play and cannot be merged on-device — proven on-device 2026-12-03), so every video row plays and merges. Downloaded tracks are saved with their real extensions (.mp4/.m4a, from the response MIME type) — AVFoundation identifies a file's container from its extension, and the old ".tmp" temp files threw "Tidak Dapat Membuka" on load even when the bytes were a valid MP4, which is why every download-time mux failed while the manual merge (real .mp4/.m4a files) worked. If the download-time merge fails for any reason, the two queued files are joined automatically as soon as both finish downloading — the same "(gabung).mp4" the manual button makes, with no tap needed. The codec is read from YouTubeKit's `codec` field (v1.0.79 read it from `mimeType`, which only carries the container, so every row showed "Video · pisah"). Ciphered (signature-protected) formats are skipped by design.
- **Terabox Unduh still fails on device (v1.0.88).** The download link needs a sign computed from `/api/home/info`, but that endpoint answers with the Terabox homepage HTML (HTTP 302 → `/`) even from a real phone — confirmed by the on-device test's "Respons Terabox bukan JSON" error and the missing `[TB] homeinfo …` log line. The shorturlinfo sign answers errno 2, and the exact web-client request shape (scene `purchased_list`, `nozip=0`) also answers errno 2. Remaining option: download the proven HLS playlist's segments and mux them to .mp4 (not built yet). Putar (in-app) and inline web playback both work.
- **Built-in extensions are beta** (on/off switches only). Userscripts fully work (create, edit, delete, import).
- **Add Torrent is experimental.** Torrent metadata works; the sequential single-file peer download is beta.
- **Instagram / Threads media are unverified.** Only Facebook media detection has been confirmed on device so far.
- **Password autofill is unverified end to end.** Saving logins and the Keychain storage work; the full autofill flow on real login pages has not been confirmed yet.

## Honest limits

What iOS does not allow in this app, stated plainly so nobody has to discover it by trial. For what is broken right now rather than impossible, see Known issues above:

Full Chrome/Firefox extension APIs or the Gecko engine; forcing DoH on WKWebView; a JavaScript debugger with breakpoints/profiler; yt-dlp/ffmpeg binaries (native AVFoundation muxing is the replacement); torrent DHT/uTP/UPnP and background seeding; a system tray; wake/shutdown; MCP server / CLI; the full 86-language catalogue; real liquid-glass refraction inside web pages (the glass look there is a CSS/material approximation — the app's own bars use the real iOS 26 glass material); a real terminal or shell inside the app; YouTube signature deciphering (ciphered formats are honestly skipped); DRM/encrypted streams; adding buttons to Apple's system photo picker; opening other apps' containers.

## Build from source

Pushes to `main` build automatically on GitHub Actions (macOS runner + XcodeGen) and publish the unsigned IPA to the rolling release above. To build locally on a Mac:

```
brew install xcodegen
xcodegen generate
xcodebuild -project MDM.xcodeproj -scheme MDM -configuration Release -sdk iphoneos -archivePath build/MDM.xcarchive archive CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
```

The `.app` inside the archive is packaged into the IPA the same way the workflow does it (`Payload/` + zip). No signing identity is required or used.

## Privacy

Downloads and browsing stay on the device. There is no account, no analytics and no tracking. AI provider keys live only in the iOS Keychain. Ask AI and Translate send the page text you choose to the provider you chose; nothing else leaves the device.

## License

GPL-3.0, like the original. See `LICENSE`.
