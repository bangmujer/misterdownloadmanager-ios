# Limitations

What iOS does not allow in this app, and what is broken or unverified right now — stated plainly so nobody has to discover it by trial.

## Platform restrictions (by design, not bugs)

- Full Chrome/Firefox extension APIs or the Gecko engine; forcing DNS over HTTPS on WKWebView.
- A JavaScript debugger with breakpoints or a profiler; device emulation.
- `yt-dlp` / `ffmpeg` binaries (native AVFoundation muxing is the replacement).
- Torrent DHT, uTP, UPnP, and background seeding.
- A system tray; waking or shutting down the phone; an MCP server / CLI.
- A real terminal or shell inside the app.
- YouTube signature deciphering (ciphered formats are skipped by design).
- DRM/encrypted streams: they never appear in the media finder and cannot be downloaded on iOS.
- Adding buttons to Apple's system photo picker; opening other apps' containers.
- The full 86-language catalogue of the original Rust app is not included.

## Known issues (verified on a real device)

- **Terabox direct download still fails.** The download link needs a sign computed from `/api/home/info`, but that endpoint answers with the Terabox homepage HTML (HTTP 302 → `/`) even from a real phone. The shorturlinfo sign answers errno 2. Remaining option: download the proven HLS playlist's segments and mux them to `.mp4` (not built yet). Play (in-app) and inline web playback both work.
- **Add Torrent is experimental.** Torrent metadata works; the sequential single-file peer download is beta.
- **Password autofill is unverified end to end.** Saving logins and the Keychain storage work; the full autofill flow on real login pages has not been confirmed yet.
- **A backup passphrase cannot be recovered.** The whole backup file is encrypted with the passphrase you choose; there is no reset and no backdoor — forgetting it makes the backup unreadable.
- **Instagram / Threads media are unverified.** Only Facebook media detection has been confirmed on device so far.
- **YouTube PO-token attestation does not complete on device.** The app's own Web PO-token module stalls at the runtime step (the BotGuard interpreter will not load in the hidden WebView); downloads do not need it while the visionOS client path works, and the failure is logged with its underlying error.
- **Made-for-kids and some bot-gated YouTube videos can still fail** (the visionOS request is bot-gated for some videos; the app falls back to the iOS client and downloads can 403 past the first chunks).
- **Built-in extensions are beta** (on/off switches only). Userscripts fully work (create, edit, delete, import).
- **The scheduler only gates downloads while the app is running.** iOS cannot wake the app to start a scheduled download.
- **Video format limits:** VP9/AV1 rows are hidden because iPhones cannot decode them in AVFoundation and they cannot be merged into MP4 on-device. Downloaded audio is MP3/M4A/AAC/FLAC/WAV; video is MP4/MOV/M4V.

## Fixed in past releases (kept here so they are not re-reported)

- Browser cleanup hiding site headers (v1.1.1): the generic ad cleanup ran substring selectors on every site (GitHub's header, Vidio's navigation). Both selectors now only run on Terabox, and cleanup can never hide a page's header, nav, or main element.
- GitHub drawer jumping and unreachable items (v1.1.3–v1.1.5): the bottom-bar lift script lifted the drawer; full-height panels are now excluded and drawer content gets scroll padding instead.
- Terabox and Reddit pages rendering blank (v1.1.10): ad-hiding paths could hide the app root or the feed container; all hide paths now refuse root containers and containers holding original content.
- GitHub run-summary sheet floating mid-screen (v1.1.11): docked dialog sheets are excluded from lifting.
