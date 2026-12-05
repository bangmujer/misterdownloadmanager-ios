# App — kerangka aplikasi

Entry point + tab bar + model bersama. Isi folder ini:

- `MDMApp.swift` — `App` + `AppDelegate` (event sesi unduh background).
- `ContentView.swift` — tab bar bawah (Downloads, Browser, AI, My Files, Tools) + tampilan daftar unduhan.
- `Models.swift` — model bersama: kategori/status unduhan, `DownloadItem`, `AppSettings`, tema.
- `DesignSystem.swift` — warna, tipografi, jarak, dan komponen UI yang dipakai semua tab.
- `SecondaryViews.swift` — layar Settings.
- `ToolsHubView.swift` — hub Tools (semua alat dalam satu tempat).
- `KeyboardDismiss.swift` — ketuk area kosong menyembunyikan keyboard.
- `DiagnosticLogView.swift` — penampil log diagnostik in-app (`[TB]`/`[DL]`/`[LA]`).
