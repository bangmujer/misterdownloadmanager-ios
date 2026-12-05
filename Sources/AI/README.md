# AI — tab AI

- `AIChatView.swift` — tab chat AI (multi-turn, sidebar sesi ala ChatGPT).
- `AIChatSessions.swift` — sesi & proyek chat (tersimpan di `mdm-ai-chats.json`).
- `AIAgentTools.swift` — agent tools yang bisa dipanggil model (hanya provider OpenAI-shape).
- `AIModelDiscovery.swift` — baca daftar model dari API provider + model custom.
- `AIUsage.swift` — token usage per jawaban.
- `ChatImageViewer.swift` — penampil gambar lampiran chat.
- `MarkdownChatView.swift` — render Markdown jawaban AI (tanpa dependensi).
- `VoiceInput.swift` — speech-to-text untuk komposer AI (id-ID).

Provider & kunci API-nya tinggal di `Browser/BrowserAI.swift` (dipakai bersama tab Browser).
