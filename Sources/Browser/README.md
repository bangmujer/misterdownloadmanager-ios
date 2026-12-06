# Browser — browser web MJR Browser

Semua yang berhubungan dengan menjelajah: `Browser` (sesi, WebView,
chrome bawah, lift script, bypass script), `BrowserAI`, DevTools
(`DevTools`), kata sandi (`PasswordStore`, `PasswordViews`), forensik
web (`WebForensics`, `ForensicsTools`), unduh source web
(`WebSourceDownloader`), deteksi media (`MediaDetector`, `VideoGrabber`),
statistik blokir (`BlockStats`), log diagnostik (`DiagnosticLogView`),
pemindai QR (`QRScannerView`), dan menu lewati timer (`TimerBypassMenu`).

Catatan: userscript-nya sendiri tinggal di `../Userscripts/`; skrip
inline yang masih menempel di `Browser.swift`/`WebForensics.swift`
(Javascript dalam literal Swift) sengaja tidak dipindah — memisahnya
akan memutus akses `private` antar file.
