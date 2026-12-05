# Downloads — mesin unduh

Antrean + eksekusi unduhan. Isi folder ini:

- `DownloadStore.swift` — state unduhan (item, antrean, pengaturan, impor userscript).
- `DownloadEngine.swift` — unduhan multi-segmen (range request, resume, pembatas kecepatan).
- `DownloadLiveActivity.swift` — Live Activity unduhan (Dynamic Island + Lock Screen). **iOS saja**: ActivityKit belum tersedia di Mac Catalyst, jadi file ini dikompilasi keluar di Mac (guard `#if !targetEnvironment(macCatalyst)`) dan `DownloadStore.syncLiveActivity()` jadi no-op di sana.
- `MediaMuxer.swift` — gabung video + audio jadi satu .mp4 (AVFoundation, tanpa re-encode).
- `ArchiveAndRemote.swift` — ekstraksi ZIP + server file jarak jauh (WiFi).
