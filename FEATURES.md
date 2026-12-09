# Features

Detailed reference for MJR Browser. Features marked **experimental** or **beta** are implemented but have known limits or are unverified on device; see [LIMITATIONS.md](LIMITATIONS.md) for the full list.

## Download Manager (stable)

- Segmented HTTP/HTTPS downloads: up to 60 connections per file, up to 5 files at once, resume from bytes already on disk, per-segment progress, speed limiting, automatic retry of dropped connections.
- Smart filenames: the server's declared filename (`Content-Disposition`, including presigned/CDN URLs) wins over opaque URL IDs; token suffixes after the extension are stripped.
- Add URL with a probe (size, resume support, MIME type, filename), referer, and checksum verification (MD5 / SHA-1 / SHA-256).
- Categories (Video, Music, Documents, Compressed, Programs, Images, Torrents, Other), search, queue / start-all / pause-all, and a scheduler window. The scheduler only gates downloads while the app is running — iOS cannot wake or shut down the phone.
- ZIP extraction (paths are validated before writing). Downloaded files are visible in the Files app and can be shared, previewed, and renamed.
- Download cache management: shows temp-data size and clears orphaned `.part`/segment files from deleted or finished downloads, while keeping resume data for queued, paused, and failed downloads.
- Clipboard link detection (each link is offered once) and download notifications.
- Active downloads show a Live Activity in the Dynamic Island and on the Lock Screen (progress, speed, paused state). Downloads run on a shared background URLSession, so the system keeps them going while the app is in the background.

### Debrid (stable)

Unrestricting with your own keys, kept in the device Keychain: Real-Debrid, AllDebrid, Premiumize, TorBox, Mega-Debrid.

### Torrents (experimental)

- Torrent metadata works: `.torrent` parsing, file list, trackers, peers.
- Sequential single-file peer download is beta. No DHT, uTP, UPnP, and no background seeding.

### YouTube (stable, with limits)

- Paste a link in Tools → YouTube (or use the Browser media finder), pick a quality, download. Player requests use the visionOS client, with an iOS-client fallback.
- Video + audio arrive as separate DASH tracks and are merged into one `.mp4` automatically (AVFoundation passthrough, no re-encoding). At equal resolution the H.264 row is offered first; VP9/AV1 rows are hidden because they cannot be muxed into MP4 or played by AVFoundation on iOS.
- Rows are de-duplicated by resolution (one row per resolution, best variant first) and labelled with their codec. Files downloaded separately can be merged from the download detail screen.
- Made-for-kids videos and some bot-gated videos can still fail; the app's own Web PO-token attestation does not complete on device (see [LIMITATIONS.md](LIMITATIONS.md)). Ciphered (signature-protected) formats are skipped by design.

### MEGA (stable)

- Public file and folder links are resolved and downloaded with on-the-fly AES-128-CTR decryption, in 1 MB ranged chunks with resume. Folder contents are listed with their paths.
- Public links only (no account/login). A free-quota 509 stops a download with a clear message; the partial file stays for resume.

### Terabox (partial)

- Share links resolve in-app and the file list shows. Play streams the HLS playlist (`/share/streaming`, HMAC-signed, qualities 1080 → 720 → 480 → 360).
- In the Browser tab, Terabox share pages play inline in the web view. Video pages and the share list no longer render blank: the ad cleanup cannot hide the video view container or the file-list container while the page is still rendering. Streams keep working without logging in: when the file-info API refuses anonymous access, the player reads the file list, share ID, and owner key from the page's own state and builds the stream URL directly.
- Large empty gaps left by failed ad slots are folded away on every site, so footers and the content below them move up (for example, the COMPANY footer on MediaFire download pages). Ad slots holding only an iframe and wrappers whose minimum height forces trailing space are handled too.
- A floating "Unduh di MJR Browser" button on Terabox share pages sends the share link straight to the Terabox downloader, prefilled.
- Direct download (Unduh) does not work: the download-sign endpoint (`/api/home/info`) answers with the Terabox homepage HTML even from a real phone. See [LIMITATIONS.md](LIMITATIONS.md).

## Browser (stable)

A WKWebView browser with a Safari-style floating glass navbar (back / address pill / tabs / ⋯ menu) over a Chrome-style tab system.

- **Tabs:** unlimited tabs, live snapshot previews, favicons, search filter, tab overview grid, tab groups (name + colour + favicon collage), incognito tabs with a non-persistent data store, and inactive tabs (unused for 21+ days). Open tabs are restored after the app restarts — they reload fresh; back/forward history and private tabs are not restored.
- **Start page:** search box with voice search (on-device recognition first, network fallback), QR scan and Paste Link, favourites grid, and a privacy card with factual stats. Google is the default search engine (DuckDuckGo, Bing, Yahoo, Ecosia, and Brave are available).
- **Address pill:** shows just the host when idle and the full URL when tapped; page-load progress fills the pill itself. Tapping the pill opens the field with the whole URL selected. Typing shows matching suggestions from bookmarks and visited pages, including bare host names.
- **Collapsing chrome:** scrolling down shrinks the bottom bar to a host pill; the floating DevTools and media buttons hide with it. Scrolling up (or tapping the pill) restores everything.
- **Gestures, zoom, print:** edge swipe for back/forward, pull-to-refresh, long-press reload for a hard reload — each toggleable, in Settings → Browser → Gestur. Swipe the address pill left/right to switch browser tabs (also toggleable). Per-site zoom (50–200%) is remembered per host. Printing uses WKWebView's print formatter (AirPrint / Save as PDF).
- **Per-site configuration:** a master switch plus User-Agent, Desktop mode, Images, and JavaScript overrides per host, with Reset. Compatibility mode strips AdBlock rules, userscripts, and the desktop user agent on DRM/video hosts so FairPlay keeps working.
- **Keyboard shortcuts:** Cmd+T / R / L / F / D / W, Cmd+[ / ], Cmd+Option+Left/Right to switch browser tabs, zoom and print, from a hardware keyboard — on iPad too. Also Cmd+N new download, Cmd+J Downloads, Cmd+, Settings, Cmd+1…5 switch app tabs, Cmd+Shift+B sidebar.
- **Reader mode, translate, find in page, reading list:** clean article view with adjustable text size; in-place Google Translate (page text goes through Google's servers; reload restores the original); match count + next/previous; save pages for later.
- **macOS (Mac Catalyst):** the same app ships as a Universal DMG (Apple Silicon + Intel). On macOS Tahoe (26), run `xattr -cr /Applications/MJR\ Browser.app` in Terminal once after copying it to Applications; on older macOS, right-click the app and choose Open.
- **macOS browser (Floating Chrome v1.1.20, K):** full-bleed page with a floating pill toolbar (sidebar toggle, back/forward, address pill, media, DevTools, share, tabs, new tab, settings, more menu) and a slide-in sidebar overlay (Start Page, tab groups, open tabs, bookmarks, reading list, history) summoned by the pill toggle or Cmd+Shift+B; the app title + AI / My Files / Tools at the bottom of the sidebar open as panel overlays, Unduhan switches to the Downloads tab. Browser is the default tab. HTTP errors (e.g. 429) show as a system alert sheet. Start Page uses smaller translucent favourite cards and compact recent/recommended rows; Downloads rows are translucent glass cards. No floating bottom pill and no sheet on Mac — the remaining actions live in toolbar buttons and a native menu. Menu bar: Cmd+N new download, Cmd+J open Downloads, Cmd+, Settings, Cmd+1…5 switch tabs, Cmd+Shift+B toggle sidebar. Unified shell: resizable/collapsible app sidebar with Terbaru + Favorit (tap opens in browser). Downloads: compact table + status filter/search/sort + context menu (open file, show in Finder). My Files: locations sidebar (Downloads/Documents/Library/Caches/tmp) over the same editors + Quick Look. Tools: category sidebar + the same real tools. Shortcuts: Cmd+Shift+T reopen closed tab, Cmd+Option+I DevTools, Cmd+Option+Left/Right switch browser tabs (Cmd+W close tab already existed); browser sidebar tabs have a Duplicate/Close context menu.
- **Mac native (Chromium) — Chrome features (v1.2.0, native app only):** page translate — toolbar button translates the open page into 20 languages (source auto-detected, original text kept in-page for one-tap restore, Google Translate web endpoint, no API key); Chrome Web Store extensions — paste a store URL or 32-letter extension ID, Chromium downloads and installs it in the background (active from the next launch, kept updated), Load Unpacked works immediately, management list with enable/disable/reload/uninstall; Widevine DRM — CDM downloaded from Google by Chromium's component updater, status + install-now in the app, software-only (L3) so Verified-Media-Path services may refuse or cap quality. Chrome Sync / Google sign-in are not available (Google closed Sync to third-party Chromium browsers in 2021). Chrome DevTools — the real Chromium DevTools (Elements, Console, Network, Sources, Application, …) in its own window (CEF cannot dock it inside the browser window like Chrome); toolbar button, Cmd+Option+I, or right-click → Inspect Element. Shortcuts: Cmd+T new tab, Cmd+W close tab, Cmd+R reload, Cmd+L focus address bar, Cmd+[ / ] back/forward, Cmd+Option+Left/Right switch tabs.
- **Mac native (Chromium) — Chrome native messaging host (v1.2.0):** the upstream Mister Download Manager extension (Web Store id `ejoleppdfgjdndddcjoehopknmlglojp`) hands downloads to this app through a bundled helper (`mjr-native-host`, registered on launch in the Chromium/Chrome/Brave NativeMessagingHosts folders, host name `com.misterdownloadmanager.host`). Downloads go to ~/Downloads via a single-connection intake (Range resume, browser cookies, POST); the popup's recent list, pause/resume/remove work. v1 limits: explicit hand-over only — no auto-capture rules, no video button/panel, no video lookup; the full multi-connection engine is slice 2. If the app is not running, the host starts it and waits up to 10 s; if it still cannot be reached, downloads stay in the browser. **v2:** auto-capture rules (upstream DEFAULT_TYPES, 291 extensions; excluded sites honoured), the video button (panel) with lookup for direct media files and unencrypted HLS (master -> variant choices, media -> TS segments merged to one .ts; YouTube/blob/DASH/encrypted playlists answer no-choices), and a multi-connection segmented engine (probe + 8 parallel Range segments + merge, single-stream fallback). **v3:** YouTube resolver — the video button resolves YouTube pages with the iOS app's own YouTubeExtraction (YouTubeKit, VISIONOS client); only H.264 rows are offered, each paired with the best audio and merged into one .mp4 (AVFoundation passthrough, re-encode fallback; both files kept separately if the merge fails), plus progressive single-file and audio-only rows. **Downloads window (slice 2):** toolbar button or Cmd+J opens a table of all downloads from the native intake (name, progress, speed, status) with status filter, search, sorting, pause/resume/retry, open file, show in Finder, and remove; the list refreshes live while the window is open.
- **Mac native (Chromium) — tabs, Downloads, My Files / AI / Tools (native slices 2–4 + round 2):** browser tabs (tab bar, one CefPage per tab, popups open as tabs); a Downloads window (toolbar button or Cmd+J) with filter, search, sort, pause/resume/open actions; My Files (Finder-style browser, editors, ZIP, Quick Look), AI chat (sessions, projects, streaming, attachments), and Tools (API Tester, Diagnostic Log, file tools) as toolbar sheets; userscripts (import .user.js, timer bypass bundled) and AdBlock (Ghostery rules via CefRequestFilter, shield toggle — 100% network-rule coverage including hostless rules via a 4-gram substring index, plus css-display-none cosmetic filtering as injected stylesheets); Rekam Forensik (record fetch/XHR, crypto, DOM, eval, WebRTC, IndexedDB, service worker, perf and DRM/EME per host, with token recipes, replay, intercept rules, scans, JSON + HTML export — no automatic screenshots, cookies limited to document.cookie).

### AdBlock (stable)

- Ghostery filter lists (EasyList + EasyPrivacy) converted to Apple's content-blocker format, plus custom URL filters and an allowlist, with a per-site shield in the address pill. The shield opens a site popup (title, URL, reload, share) with View cookies, Site configuration, and reader mode.
- A built-in userscript hides sponsored posts in the web feeds of Facebook, Instagram, Threads, X, TikTok, YouTube (feed cards only — not in-player ads), and Reddit. It only hides page elements; no domains are blocked. Label wording changes, so hiding is best-effort.

### Extensions (userscripts stable, built-ins beta)

- Userscripts fully work: your own scripts can be created, edited, and deleted, imported from `.js` files (a `==UserScript==` block's `@name`, `@run-at`, and `@match`/`@include`/`@exclude` patterns are respected), or imported from My Files and from the Files share sheet.
- Built-in extensions are still in beta: the built-ins (including Gallery Unlock, which opens the photo gallery instead of the camera on pick-file inputs) are locked to on/off only — they can never be edited, viewed, or deleted. Full Chrome extension APIs cannot run on iOS.

### Timer Bypass (stable, with limits)

- Menu in AdBlock & Extensions / Settings with three modes (Virtual Clock 50×, Aggressive Resolver, Both) to speed up countdowns on download pages. Flow: tap Download Now → the timer is skipped → tap the Get Link button that appears yourself; the auto-tap of Get Link is off by default and can be turned on.
- Timers enforced server-side and human verification (e.g. Cloudflare) cannot be bypassed.

### Download Capture and Media Finder (stable)

- Attachment responses, common file extensions, and binary MIME types are intercepted straight into the download queue.
- Pages are scanned automatically for playable video, audio, and images (toggleable in settings). The floating film button opens the results sheet: Facebook media (verified on device), Instagram and Threads media (not yet verified on device), unencrypted HLS, and DASH. Encrypted/DRM streams never appear and cannot be downloaded on iOS; signed CDN links expire quickly.
- Picture-in-picture and background playback: on YouTube the PiP pill sits just below the player's gear icon; on other sites it floats at the video's corner. A real tap on the page is what WebKit accepts as the PiP gesture. Background playback is toggleable.

### DevTools (stable)

In-app DevTools (floating `</>` button) with four tabs: Console (page logs + JavaScript REPL), Elements (tap-to-inspect, computed style, full DOM), Network (navigation responses, live fetch/XHR, resource timing, headers, fetch/XHR bodies), and Storage (cookies, local/session storage, per-item delete). No JavaScript debugger, breakpoints, profiler, or device emulation — WKWebView does not expose those.

### Forensics (stable, with limits)

Record from the ⋯ menu while browsing; recordings are separated by host.

- Logs every fetch/XHR (with the JS file and function that called it), every WebCrypto/CryptoJS HMAC (algorithm, key material when imported, the exact message signed), key imports and hashes; decodes JWTs; links a `sign` parameter to the HMAC that produced it; parses `.m3u8` playlists; diffs cookies, localStorage, and sessionStorage.
- Tools: Copy as cURL, Export HAR, JS beautifier, API endpoint extractor (one tap to the API Tester), WebSocket frame logger, storage exporter, save any response body to Downloads, request intercept and modify (Burp-style rules for fetch/XHR), request breakpoints (auto-release after 60 s), secret scanner for downloaded JS, eval and WebAssembly detection, one-tap auto-decode, call graph, redirect and cookie chains, Service Worker and Cache snapshots, GraphQL detection and introspection, WASM exports/imports, waterfall timing, Postman and OpenAPI export, full fingerprint profile, DOM diff over time, WebRTC inspection, IndexedDB dump, JS source maps, security-sink scanner, replay with a different/no auth token, third-party tracker map, userscript generation, curl/PHP/Python replay-script generation, and a token generator with step-by-step recipes.
- DRM logging: key systems, requested config, access grants, initData/pssh (system ID + KIDs), license requests, key status, HLS `#EXT-X-KEY` and DASH ContentProtection detection, ClearKey keys, license replay scripts, session bundles, and a one-page PDF DRM report. The content key itself never leaves the CDM, so it stays invisible by design.
- Limits: only fetch/XHR can be intercepted (navigation, images, scripts, and WebSocket loads never pass through the hook); response substitution works for fetch only; a key that never passes through WebCrypto/CryptoJS (e.g. inside a WASM module) stays opaque; the license challenge is made by the CDM and cannot be rebuilt from scratch, so scripts replay the recorded challenge.

### Web Source Download (stable)

"Download Web Source" in the ⋯ menu saves the current page as a working offline copy — the live DOM as `index.html` plus every script, stylesheet, image, and font the page uses (including `url(...)` references inside CSS files), with all references rewritten to relative local paths — into a folder and a ZIP in Downloads. Limits: one page only (no crawling), at most 200 files / 100 MB total / 20 MB per file; video and audio are skipped; pages behind a login still need one.

## AI Assistant (stable)

- Providers: Gemini, ChatGPT, Claude, Balitech, and any OpenAI-compatible custom endpoint (base URL + key). Model lists are read from the provider's own API when available, with unlimited custom model IDs on top. Keys are entered in the app and stored only in the device Keychain — never in settings files. Cookie values are never sent to any AI model.
- Ask AI about the open page, or chat in the AI tab with persisted sessions and projects, Markdown rendering, and per-message token usage when the provider reports it.
- Attachments: photos, files, videos (key frames + a transcript of the first 90 seconds are analysed — no in-chat video playback; video understanding needs a provider that accepts image input, e.g. Gemini), and ZIP files (their text is extracted, capped per file and in total).
- Agent mode (OpenAI-shaped providers): 26 sandbox-scoped tools — page info, downloads, storage, API logs, and more — with user confirmation before anything acts, and a hard cap of 5 rounds.
- API Tester: inspect the app's own API traffic and re-send saved requests (secrets are redacted). Voice input uses iOS speech recognition.

## My Files (stable)

- A file browser limited to this app's own sandbox (Downloads / Documents / Library / Caches / tmp): folder navigation, sort, search, largest files, favourites, Get Info (size, dates, permissions, inode, SHA-256), and viewers/editors — syntax-coloured text, a plist editor that saves in the file's own binary/XML format, a paged hex viewer/editor, and a SQLite viewer with a SQL console, CSV export, and integrity-checked save-back.
- Files can be duplicated, compressed to ZIP, moved (never overwriting), and imported.
- Automatic backups before a delete or overwrite are off by default — deleting removes directly, and no backup folder is created. They can be turned back on from the Backups view, in which case deleted files can be restored from "Backups & Recently Deleted". Other apps' containers are not accessible from this sandbox, and nothing here attempts a sandbox escape.

## Tools (stable)

The Tools tab gathers the tools in one place, with search, sorting, and category filters: Video Grabber, Terabox, Add Torrent (beta), Debrid, Remote Control, API Tester, DevTools, Diagnostic Log, AdBlock & Extensions, Passwords, File Sharing, and Proxy & DNS. Each card opens only its own destination or settings section.

- **Settings** is a searchable hub (Download, Debrid, Proxy & DNS, Appearance & Language, Remote Control, Browser, About), with a version pill, an identity card, and grouped sections.
- **Wi-Fi file sharing:** share the Downloads folder over the local network with a QR code, using the same pairing token as Remote Control (401 without it). Foreground only, same Wi-Fi, no resume.
- **Remote control (LAN):** plain HTTP on trusted Wi-Fi with a pairing token, while the app is in the foreground.
- **Music & video player:** a Spotify-style music library that follows the app's theme. It lists every downloaded song and video, found by an automatic scan of the Downloads folder (newest first; rescans when a download finishes, on pull-to-refresh, and from the rescan button — no manual importing). Each row shows its own artwork (the file's embedded cover for audio, the first frame for a video). A mini player bar sits above the tab bar; the full now-playing sheet has a seek bar, shuffle, previous, play, next, repeat (off/all/one), and the queue. Audio keeps playing in the background (the app declares the audio background mode). Tapping a video opens it in the native Apple player (system controls, AirPlay, picture-in-picture). A Play button also appears in a completed download's detail view. Playable formats: audio MP3/M4A/AAC/FLAC/WAV, video MP4/MOV/M4V (AV1/VP9/WebM/MKV are not decodable by AVFoundation on iOS).
- **Password manager:** saved logins with autofill (Face ID required). Login metadata stays on the device; passwords live only in the Keychain. End-to-end autofill behaviour on device is still unverified — see [LIMITATIONS.md](LIMITATIONS.md).
- **Privacy:** Enhanced Tracking Protection levels (Off / Standard / Strict), per-site exceptions, HTTPS-Only mode (local/LAN hosts are exempt), incognito tabs. DNS over HTTPS cannot be forced onto WKWebView from inside an app.

Themes are System, Premium Dark, and Premium Light; the browser chrome icons follow the theme instead of staying one fixed colour. The interface language can be switched without restarting (English, Indonesian, Arabic, French, German, Japanese).

Liquid Glass (Settings → Appearance & Language): Regular (default) uses the system TabView with frosted glass, while Clear uses a Swifgram-style clear-glass tab bar — four tabs in a capsule plus a separate round Tools button, with long-press-and-drag tab scrubbing; switching styles reloads the open page. Cards and sheets stay frosted in both modes for readability. A frost slider (Clear only) thickens a thin blur veil over the clear glass for readability, and bottom controls inside the app (Downloads edit dock, Files move bar) automatically clear the measured Clear-mode bottom chrome. An option in Settings → Browser → Gestures auto-hides the tab bar while scrolling down in the Browser tab, like the collapsing chrome pill.

