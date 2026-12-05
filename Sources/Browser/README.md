# Browser — tab Browser

Browser WKWebView + semua yang menempel di halaman web. Isi folder ini:

- `Browser.swift` — browser, tab & grup tab, AdBlock, bilah bawah (termasuk chrome ala Safari v1.1.6), Ask AI sheet.
- `BrowserAI.swift` — provider AI (Gemini, ChatGPT, Claude, Balitech, custom OpenAI-compatible) + Keychain.
- `BlockStats.swift` — statistik blokir ala Brave.
- `MediaDetector.swift` — deteksi media di halaman (video/audio/gambar, HLS/DASH).
- `VideoGrabber.swift` — ekstraksi video/galeri dari HTML halaman.
- `TimerBypassMenu.swift` + `TimerBypassScript.swift` — menu & script "Lewati Timer".
- `WebExtensionImport.swift` — impor ekstensi format Chrome/Firefox/Safari + userscript.
- `WebSourceDownloader.swift` — "Unduh Source Web" (salinan offline halaman).
- `DevTools.swift` — panel DevTools ala F12 (Console, Elements, Network, Storage).
- `QRScannerView.swift` — pemindai QR dari halaman awal.
