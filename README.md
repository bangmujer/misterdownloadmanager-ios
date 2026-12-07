# MJR Browser

<p align="center">
  <img src="Sources/Assets.xcassets/AppIcon.appiconset/icon-1024.png" width="128" alt="MJR Browser logo">
</p>

<p align="center">
  <strong>An all-in-one download manager, browser, AI assistant, and developer toolkit for Apple platforms.</strong>
</p>

<p align="center">
  <a href="https://github.com/bangmujer/mjr-browser-ios-macos/releases"><img src="https://img.shields.io/github/v/release/bangmujer/mjr-browser-ios-macos" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/bangmujer/mjr-browser-ios-macos" alt="License: GPL-3.0"></a>
  <a href="#platform-compatibility"><img src="https://img.shields.io/badge/iOS-16.0%2B-black?logo=apple&logoColor=white" alt="iOS 16.0 or later"></a>
  <a href="#platform-compatibility"><img src="https://img.shields.io/badge/macOS-Catalyst-blue?logo=apple&logoColor=white" alt="macOS via Mac Catalyst"></a>
  <a href="#platform-compatibility"><img src="https://img.shields.io/badge/macOS-Native%20(Chromium)-green?logo=apple&logoColor=white" alt="macOS native (Chromium)"></a>
  <a href="https://github.com/bangmujer/mjr-browser-ios-macos/actions/workflows/build-ipa.yml"><img src="https://github.com/bangmujer/mjr-browser-ios-macos/actions/workflows/build-ipa.yml/badge.svg" alt="iOS build status"></a>
  <a href="https://github.com/bangmujer/mjr-browser-ios-macos/actions/workflows/build-mac.yml"><img src="https://github.com/bangmujer/mjr-browser-ios-macos/actions/workflows/build-mac.yml/badge.svg" alt="macOS build status"></a>
</p>

MJR Browser is a native SwiftUI app for iPhone, iPad, and Mac. It combines a segmented download manager, a full-featured web browser, an AI assistant, a file manager, and a set of developer and network tools in a single app — no account required, with downloads and browsing kept on the device.

It is a separate Swift implementation of the ideas behind [anefzaoui/misterdownloadmanager](https://github.com/anefzaoui/misterdownloadmanager) (a GPL-3.0 Rust/egui download manager for Windows, Mac, and Linux), scoped to what iOS sandboxing allows, plus an in-app browser and an AI tab. It is not affiliated with or endorsed by the original author.

## Key Features

### Download Manager

- Segmented HTTP/HTTPS downloads (up to 60 connections per file, up to 5 files at once), resume, per-segment progress, speed limiting, and automatic retry
- Smart filenames from `Content-Disposition`, checksum verification (MD5 / SHA-1 / SHA-256), categories, search, queue controls, and a scheduler (applies while the app runs)
- ZIP extraction, clipboard link detection, and Live Activity progress on the Lock Screen and Dynamic Island
- Debrid support: Real-Debrid, AllDebrid, Premiumize, TorBox, and Mega-Debrid (keys stored in the Keychain)
- Torrent metadata (`.torrent` parsing, file list, trackers, peers) and an experimental sequential single-file peer download

### Advanced Browser

- WKWebView browser with unlimited tabs, tab groups, incognito tabs, tab overview with snapshots, and session restore
- Safari-style collapsing address bar (host pill), search suggestions from bookmarks and history, and a start page with voice search, QR scan, and favourites
- AdBlock with Ghostery filter lists (EasyList + EasyPrivacy) as content-blocker rules, custom URL filters, an allowlist, and a per-site shield. Large empty gaps left by failed ad slots are folded away on every site, so the content below them moves up — including ad slots holding only an iframe and wrappers whose minimum height forces trailing space.
- Userscripts (create, edit, delete, import from `.js`, with `==UserScript==` metadata) and built-in extensions (on/off only, beta)
- Timer bypass for download-page countdowns (three modes); server-enforced timers and human verification cannot be bypassed
- Download capture from pages, a media finder (video, audio, images; HLS and DASH), picture-in-picture and background playback
- Reader mode, translate, find in page, reading list, per-site settings (user agent, desktop mode, images, JavaScript), per-site zoom (50–200%), and keyboard shortcuts

### AI Assistant

- Providers: Gemini, ChatGPT, Claude, Balitech, and any OpenAI-compatible endpoint; model lists from the provider API plus custom model IDs
- Ask AI about the open page, or chat with persisted sessions and projects, Markdown rendering, and per-message token usage
- Attachments: photos, files, videos (key frames plus a transcript of the first 90 seconds), and ZIP text extraction
- Agent mode (OpenAI-shaped providers): 26 sandbox-scoped tools, user confirmation before anything acts, 5-round cap
- API Tester and voice input; provider keys live only in the device Keychain

### File Manager

- Sandbox-scoped browser (Downloads, Documents, Library, Caches, tmp) with sort, search, largest files, and favourites
- Get Info (size, dates, permissions, inode, SHA-256); viewers and editors for syntax-coloured text, plist (binary/XML), hex, and SQLite (SQL console, CSV export)
- Duplicate, compress to ZIP, move (never overwrites), and import; automatic backups before delete or overwrite are off by default

### Developer Tools

- In-app DevTools: Console (page logs + JavaScript REPL), Elements (tap-to-inspect, computed style, DOM), Network (navigation, fetch/XHR, timing, headers, bodies), Storage (cookies, local/session storage)
- Forensics recording: fetch/XHR log, WebCrypto/CryptoJS HMAC tracing, JWT decoding, cookie and storage diff, HAR and cURL export, request intercept and breakpoints, secret scanner, fingerprinting detection, and DRM event logging
- Download a page as an offline copy, full-page PDF screenshot, download all images as a ZIP, and download the video currently playing

### Network & Privacy Tools

- Proxy and DNS settings; Enhanced Tracking Protection (Off / Standard / Strict) with per-site exceptions; HTTPS-Only mode; incognito tabs
- Wi-Fi file sharing (Downloads folder, QR code, pairing token) and LAN remote control (HTTP, pairing token, foreground only)
- Password manager: saved logins with autofill (Face ID); passwords live only in the Keychain
- MEGA public links (AES-128-CTR, chunked download with resume); Terabox share links (file list and HLS streaming, working without logging in — when the file-info API refuses anonymous access, the player reads the file list from the page itself; share pages have a floating button that sends the link to the Terabox downloader; direct download is limited — see [Limitations](LIMITATIONS.md))

### Media Detection & Analysis

- Automatic page scan for playable video, audio, and images; Facebook media verified on device; unencrypted HLS and DASH
- YouTube: link download with a quality picker; video + audio merged into one `.mp4` (H.264). VP9/AV1 rows are hidden because they cannot be muxed or played on iOS
- Music and video player: Spotify-style library scanned from Downloads, background audio, now-playing sheet with queue, shuffle, and repeat; video plays in the native player (AirPlay, picture-in-picture)

See [FEATURES.md](FEATURES.md) for the detailed feature reference, including what is stable and what is experimental.

## Platform Compatibility

| Platform | Minimum OS | Distribution | Status |
|---|---|---|---|
| iOS / iPadOS (iPhone, iPad) | iOS 16.0 | Unsigned IPA | Available |
| macOS (Apple Silicon + Intel) | Mac Catalyst | Universal DMG | Available |
| macOS Native (Chromium / CEF) | macOS 14.0 | Per-arch DMG (arm64 333 MB, Intel 385 MB) | Available |
| Android / Windows / Linux | — | Native apps | Separate repo: [misterdownloadmanager-multiplatform](https://github.com/bangmujer/misterdownloadmanager-multiplatform) — Windows C# WPF + CefSharp, Linux C# GtkSharp + CEF, Android Kotlin + system WebView (Flutter port retired in v0.4.0) |

iPad has its own layout (sectioned sidebar, two-column Downloads); macOS opens on the Browser in Floating Chrome: a full-bleed page with a floating pill toolbar and a slide-in sidebar (Start Page, tab groups, tabs, Saved), AI/My Files/Tools as panel overlays. Other tabs live in a unified Mac shell (app sidebar with navigation + recent + favourites); Downloads is a compact table with filters/search/sort, My Files is Finder-style with a locations sidebar, and Tools is a category workspace. Builds run on GitHub Actions for every push to `main`.

## Installation

Download the latest build from the [releases page](https://github.com/bangmujer/mjr-browser-ios-macos/releases):

- **iOS / iPadOS** — [mjrbrowser-unsigned.ipa](https://github.com/bangmujer/mjr-browser-ios-macos/releases/download/latest/mjrbrowser-unsigned.ipa) (unsigned IPA; install with AltStore, Sideloadly, ESign, or TrollStore where supported)

  ```sh
  curl -L -o mjrbrowser-unsigned.ipa https://github.com/bangmujer/mjr-browser-ios-macos/releases/download/latest/mjrbrowser-unsigned.ipa
  ```

- **macOS** — [MJRBrowser.dmg](https://github.com/bangmujer/mjr-browser-ios-macos/releases/download/latest/MJRBrowser.dmg) (Universal, Apple Silicon + Intel)

  ```sh
  curl -L -o MJRBrowser.dmg https://github.com/bangmujer/mjr-browser-ios-macos/releases/download/latest/MJRBrowser.dmg
  ```

- **macOS Native (Chromium / CEF)** — a separate native Mac app with the real Chromium engine (CEF 158), built alongside the Catalyst app above. Download the DMG for your architecture from the [releases page](https://github.com/bangmujer/mjr-browser-ios-macos/releases): [MJRBrowser-Native-arm64.dmg](https://github.com/bangmujer/mjr-browser-ios-macos/releases/download/latest/MJRBrowser-Native-arm64.dmg) (Apple Silicon, 333 MB) or [MJRBrowser-Native-intel.dmg](https://github.com/bangmujer/mjr-browser-ios-macos/releases/download/latest/MJRBrowser-Native-intel.dmg) (Intel, 385 MB).

  ```sh
  curl -L -o MJRBrowser-Native-arm64.dmg https://github.com/bangmujer/mjr-browser-ios-macos/releases/download/latest/MJRBrowser-Native-arm64.dmg
  ```

  Install it the same way as the Catalyst app: drag into Applications, then run `xattr -cr /Applications/"MJR Browser Native.app"` once (unsigned — Tahoe needs the quarantine cleared). It has page translate, Chrome Web Store extensions, Widevine (L3), and Chrome DevTools, plus a Chrome native messaging host so the upstream Mister Download Manager extension can hand downloads to the app — with auto-capture, a video button with lookup, and multi-connection segmented downloads — and a YouTube resolver that merges video+audio into one .mp4, and a Downloads window (toolbar button or Cmd+J) listing every download with progress, speed, and pause/resume/open actions — see [FEATURES.md](FEATURES.md). Automatic install with an architecture choice is documented below under Installing on macOS.

### Installing on macOS (including Hackintosh)

**Automatic install:** download `install-mjr-browser.sh` and run it — it downloads the latest DMG, copies the app to Applications, clears the quarantine attribute, and opens the app:

  ```sh
  curl -L -o install-mjr-browser.sh https://raw.githubusercontent.com/bangmujer/mjr-browser-ios-macos/main/install-mjr-browser.sh
  bash install-mjr-browser.sh
  ```

**Automatic install (native):** download `install-mjr-browser-native.sh` and run it — it detects your architecture automatically (Apple Silicon or Intel), downloads the latest native DMG, copies the app to Applications, clears the quarantine attribute, and opens the app:

  ```sh
  curl -L -o install-mjr-browser-native.sh https://raw.githubusercontent.com/bangmujer/mjr-browser-ios-macos/main/install-mjr-browser-native.sh
  bash install-mjr-browser-native.sh
  ```

  To install the other architecture explicitly:

  ```sh
  bash install-mjr-browser-native.sh --arm    # Apple Silicon
  bash install-mjr-browser-native.sh --intel  # Intel
  ```

**Manual install:**

1. Open the downloaded DMG and drag **MJR Browser** into **Applications**. (Don't run it from inside the DMG.)
2. First launch — the app is unsigned, so Gatekeeper steps in:
   - **macOS Tahoe (26):** in Terminal, run once:
     ```sh
     xattr -cr /Applications/MJR\ Browser.app
     ```
     Then double-click the app in Applications. (Right-click → Open no longer bypasses Gatekeeper for unsigned apps on Tahoe.)
   - **Older macOS:** right-click the app and choose **Open**, then click **Open** in the dialog.
3. No Apple ID, App Store, or paid developer account is needed.

**Troubleshooting**

- `xattr: No such file` — the app isn't in Applications yet. Copy it there first (step 1), then run the command.
- `The application "Mister Download Manager" can't be opened` on DMG **v1.1.15 / v1.1.16** — those builds shipped the app binary without the executable bit. Fix the installed copy with:
  ```sh
  chmod +x /Applications/"Mister Download Manager.app"/Contents/MacOS/"Mister Download Manager"
  ```
  This is fixed in **v1.1.17** and later — just download the latest DMG.
- **Hackintosh:** the same steps apply. The DMG is a Universal binary (Intel x86_64 included), so Intel Hackintoshes work — tested on a MacBookPro15,2 (Core i5-8365U) running macOS Tahoe 26.4.

The IPA is unsigned and is not distributed through the App Store; a sideloading tool is required. Versioned releases (`v1.x.x`) and the rolling `latest` release are published for every green push to `main`. The installed version is shown in Settings → About.

### Release history

Every version has its own release page with the changelog for that
version: [v1.2.0](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.2.0),
[v1.1.21](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.21),
[v1.1.20](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.20),
[v1.1.19](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.19),
[v1.1.18](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.18),
[v1.1.17](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.17),
[v1.1.16](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.16),
[v1.1.15](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.15),
[v1.1.14](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.14),
[v1.1.13](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.13),
[v1.1.12](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.12),
[v1.1.11](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.11),
[v1.1.10](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.10),
[v1.1.9](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/v1.1.9).
The rolling build is on the
[latest](https://github.com/bangmujer/mjr-browser-ios-macos/releases/tag/latest)
release page. Versions before v1.1.9 have no GitHub release page (see
[CHANGELOG.md](CHANGELOG.md) for their notes). v1.2.0 is published with all four files, including both native DMGs.

## Build from Source

Requires a Mac with Xcode 16 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen). See [BUILDING.md](BUILDING.md) for the full guide, including the macOS Universal build.

```sh
brew install xcodegen
xcodegen generate
xcodebuild -project MJRBrowser.xcodeproj -scheme MJRBrowser -configuration Release -sdk iphoneos -archivePath build/MJRBrowser.xcarchive archive CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
```

The `.app` inside the archive is packaged into the IPA the same way the workflow does it (`Payload/` + zip). No signing identity is required or used.

## Limitations

iOS sandboxing rules out some capabilities, and a few features are experimental or unverified on device. The short version:

- Terabox direct download is not working (the download-sign endpoint returns the Terabox homepage instead of JSON); streaming and inline web playback work
- Torrent peer download is experimental (metadata works; no DHT, uTP, UPnP, or background seeding)
- Password autofill and Instagram/Threads media detection are unverified end to end on device
- No DRM/encrypted stream downloads, no JavaScript debugger with breakpoints, no forced DNS-over-HTTPS on WKWebView

See [LIMITATIONS.md](LIMITATIONS.md) for the full list.

## Privacy & Security

Downloads and browsing stay on the device. There is no account, no analytics, and no tracking. AI provider keys, debrid keys, and the remote-control token live only in the iOS Keychain. Ask AI and Translate send the page text you choose to the provider you chose; nothing else leaves the device. See [PRIVACY.md](PRIVACY.md) for the full statement.

## Documentation

- [CHANGELOG.md](CHANGELOG.md) — release history by version
- [FEATURES.md](FEATURES.md) — detailed feature reference (stable vs. experimental)
- [BUILDING.md](BUILDING.md) — building from source, CI, and the release process
- [LIMITATIONS.md](LIMITATIONS.md) — platform restrictions and known issues
- [PRIVACY.md](PRIVACY.md) — data handling, Keychain usage, and network communication

## License & Credits

GPL-3.0 — see [LICENSE](LICENSE). Based on the ideas of [anefzaoui/misterdownloadmanager](https://github.com/anefzaoui/misterdownloadmanager) (GPL-3.0); this is a separate implementation, not affiliated with the original author.

Developed by [bangmujer](https://github.com/bangmujer). The Android, Windows, and Linux port lives in [misterdownloadmanager-multiplatform](https://github.com/bangmujer/misterdownloadmanager-multiplatform).
