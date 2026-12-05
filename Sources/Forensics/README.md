# Forensics — perekam forensik & API Tester

- `WebForensics.swift` — "Rekam Forensik": semua yang dilakukan halaman saat merekam (fetch/XHR, WebCrypto/HMAC, JWT, token, DRM, cookie, storage, fingerprint, replay, ekspor).
- `ForensicsTools.swift` — tujuh alat RE pelengkap: Copy as cURL, Export HAR, JS beautifier, API endpoint extractor, WebSocket logger, storage exporter, simpan body respons.
- `ApiTester.swift` — API Tester (komposer request HTTP ala Postman mini); bisa menerima request dari rekaman forensik.
