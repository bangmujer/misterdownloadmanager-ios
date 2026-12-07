# Userscripts — skrip injeksi halaman web

Skrip JavaScript yang disuntikkan ke setiap halaman web MJR Browser.
Saat ini: `TimerBypassScript` (lewati timer / jam virtual) dan `AutoNormalScript` (otomatisasi form inspeksi E&I).

Skrip inline yang masih menempel di `Browser.swift` dan
`WebForensics.swift` (hook forensik, lift bar bawah, bypass Terabox)
belum dipindah ke sini — mereka memakai `private` dari file pemiliknya.
Kalau suatu saat diekstrak, taruh di folder ini.
