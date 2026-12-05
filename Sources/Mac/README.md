# Mac — dukungan macOS (Mac Catalyst)

Kode yang hanya berlaku di Mac — atau yang harus dikompilasi keluar
di iOS — tinggal di sini, di balik guard
`#if targetEnvironment(macCatalyst)`.

Target Catalyst + paket DMG Universal (Intel + Apple Silicon) mendarat
di v1.1.8; folder ini disiapkan dulu di v1.1.7 supaya strukturnya
sudah rapi sebelum kodenya datang.
