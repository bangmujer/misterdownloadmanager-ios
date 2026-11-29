# Mister Download Manager — iOS

A native SwiftUI reimplementation of [anefzaoui/misterdownloadmanager](https://github.com/anefzaoui/misterdownloadmanager) (a GPL-3.0 Rust/egui download manager for Windows, Mac and Linux), scoped to what iOS sandboxing actually allows — plus a full in-app web browser and an AI tab. Built for iOS 16 and later.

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

A WKWebView browser with a Safari-style floating glass navbar (back / address pill / tabs / ⋯ menu) over a Chrome-style tab system. The address pill shows just the host when idle and the full URL when tapped; page-load progress fills the pill itself. The ⋯ menu is a Via-style bottom sheet: an icon grid grouped by function, with swipeable pages.

- **Tabs:** unlimited tabs, live snapshot previews, favicons, search filter, tab overview grid, tab groups (name + colour + favicon collage), incognito tabs with a non-persistent data store, and inactive tabs (unused for 21+ days). Open tabs are restored after the app restarts — they reload fresh; back/forward history and private tabs are not restored
- **Start page:** search box, favourites grid, and a privacy card with factual stats. Google is the default search engine (DuckDuckGo, Bing, Yahoo, Ecosia and Brave are available)
- **AdBlock:** Ghostery filter lists (EasyList + EasyPrivacy snapshot 22 Nov 2026, ~130k rules converted to Apple's content-blocker format) plus custom URL filters and an allowlist, with a per-site shield in the address pill. The shield opens a site popup (title, URL, reload, share) with View cookies, Site configuration and reader mode
- **Extensions:** JavaScript userscripts — real Chrome extensions cannot run on iOS. The built-in extensions (including Gallery Unlock, which opens the photo gallery instead of the camera on pick-file inputs) are locked: they can only be turned on or off, never edited, viewed or deleted. Your own scripts can be created, edited and deleted, imported from `.js` files (a `==UserScript==` block's `@name`, `@run-at` and `@match`/`@include`/`@exclude` patterns are respected), or imported from My Files and from the Files share sheet
- **Download capture:** attachment responses, common file extensions and binary MIME types are intercepted straight into the download queue
- **Media finder:** pages are scanned automatically for playable video, audio and images (toggleable in settings). The floating film button opens the results sheet: Facebook, Instagram and Threads media, YouTube (progressive formats download directly; adaptive video+audio is muxed into one file), unencrypted HLS, and DASH. Encrypted/DRM streams never appear and cannot be downloaded on iOS; signed CDN links expire quickly
- **Picture in Picture + background playback:** on YouTube the PiP pill sits just below the player's gear icon; on other sites it floats at the video's corner. A real tap on the page is what WebKit accepts as the PiP gesture. Background playback is toggleable
- **Terabox:** share links are resolved in-app (file list, download, and Putar playback in AVPlayer), with honest error messages for region blocks, expired sessions and links that need verification in the browser. SnapSave and fdown pages get their ad/popup layers cleaned up
- **DevTools (F12):** Console (page logs + JavaScript REPL), Elements (tap-to-inspect, computed style, full DOM), Network (navigation responses, live fetch/XHR, resource timing, headers and fetch/XHR bodies) and Storage (cookies, local/session storage, per-item delete). No JavaScript debugger, breakpoints, profiler or device emulation — WKWebView does not expose those
- **Password manager:** saved logins with autofill (Face ID required). Login metadata stays on the device; passwords live only in the Keychain
- **Privacy:** Enhanced Tracking Protection levels (Off / Standard / Strict), per-site exceptions, HTTPS-Only mode (local/LAN hosts are exempt), incognito tabs. DNS over HTTPS cannot be forced onto WKWebView from inside an app, and the Gecko engine cannot run on a non-jailbroken phone, so blocking runs through WebKit content rules + userscripts
- **Reader mode, translate, find in page, reading list:** clean article view with adjustable text size; in-place Google Translate (page text goes through Google's servers; reload restores the original); match count + next/previous; save pages for later
- **Gestures, zoom, print:** edge swipe for back/forward, pull-to-refresh and long-press reload for a hard reload — each toggleable. Per-site zoom (50–200%) is remembered per host. Printing uses WKWebView's print formatter (AirPrint / Save as PDF)
- **Per-site configuration:** a master switch plus User-Agent, Desktop mode, Images and JavaScript overrides per host, with Reset. Compatibility mode strips AdBlock rules, userscripts and the desktop user agent on DRM/video hosts so FairPlay keeps working
- **Keyboard shortcuts:** Cmd+T / R / L / F / D / W, Cmd+[ / ], zoom and print, from a hardware keyboard

## AI

Keys are entered in the app and stored only in the device Keychain — never in settings files. Cookie values are never sent to any AI model.

- Providers: Gemini, ChatGPT, Claude, Balitech, and any OpenAI-compatible custom endpoint (base URL + key). Model lists are read from the provider's own API when available, with unlimited custom model ids on top
- Ask AI about the open page, or chat in the AI tab with persisted sessions and projects, Markdown rendering, and per-message token usage when the provider reports it
- Attachments: photos, files, videos (key frames + a transcript of the first 90 seconds are analysed — no in-chat video playback) and ZIP files (their text is extracted, capped per file and in total)
- Agent mode (OpenAI-shaped providers): 26 sandbox-scoped tools — page info, downloads, storage, API logs and more — with user confirmation before anything acts, and a hard cap of 5 rounds
- API Tester: inspect the app's own API traffic and re-send saved requests (secrets are redacted). Voice input uses iOS speech recognition

## My Files

A file browser limited to this app's own sandbox (Downloads / Documents / Library / Caches / tmp): folder navigation, sort, search, largest files, favourites, Get Info (size, dates, permissions, inode, SHA-256), and viewers/editors — syntax-coloured text, a plist editor that saves in the file's own binary/XML format, a paged hex viewer/editor, and a SQLite viewer with a SQL console, CSV export and integrity-checked save-back. Files can be duplicated, compressed to ZIP, moved (never overwriting) and imported.

Before a delete or overwrite, a backup copy is made automatically and can be restored from "Backups & Recently Deleted" — this can be turned off in settings, in which case deleted files cannot be restored. Other apps' containers are not accessible from this sandbox, and nothing here attempts a sandbox escape.

## Tools

- **Settings** as a short category menu (Download, Debrid, Proxy & DNS, Appearance & Language, Remote Control, Browser, About). Each Tools card opens only its own settings section
- **WiFi file sharing:** share the Downloads folder over the local network with a QR code, using the same pairing token as Remote Control (401 without it). Foreground only, same Wi-Fi, no resume
- **Remote control (LAN):** plain HTTP on trusted Wi-Fi with a pairing token, while the app is in the foreground

Themes are System, Premium Dark and Premium Light; the browser chrome icons follow the theme (light on dark backgrounds, dark on light ones) instead of staying one fixed colour. The interface language can be switched without restarting.

## Honest limits

What iOS does not allow in this app, stated plainly so nobody has to discover it by trial:

Real Chrome/Firefox extensions or the Gecko engine; forcing DoH on WKWebView; a JavaScript debugger with breakpoints/profiler; yt-dlp/ffmpeg binaries (native AVFoundation muxing is the replacement); torrent DHT/uTP/UPnP and background seeding; a system tray; wake/shutdown; MCP server / CLI; the full 86-language catalogue; real liquid-glass refraction inside WKWebView (the glass look is a CSS/material approximation); a real terminal or shell inside the app; YouTube signature deciphering (ciphered formats are honestly skipped); DRM/encrypted streams; adding buttons to Apple's system photo picker; opening other apps' containers.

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
