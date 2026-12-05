# Settings — kata sandi & secrets

- `PasswordStore.swift` — penyimpanan login + gerbang Face ID / kode perangkat untuk autofill.
- `PasswordViews.swift` — daftar kata sandi tersimpan.
- `SecretsStore.swift` — secrets yang tidak boleh ada di file JSON biasa (kunci AI, kunci Debrid, dsb.) — semuanya di Keychain.
