# Cloud — layanan luar

Satu folder per layanan (client + tampilan). Isi folder ini:

- `TeraboxClient.swift` + `TeraboxView.swift` — resolver link share Terabox (anonim) + pemutar HLS.
- `MegaClient.swift` + `MegaView.swift` — downloader MEGA (link publik, dekripsi AES-128-CTR on-the-fly).
- `DebridClient.swift` — unrestrict Real-Debrid, AllDebrid, Premiumize, TorBox, Mega-Debrid (kunci sendiri, di Keychain).
- `TorrentClient.swift` + `TorrentPeer.swift` — metadata .torrent/magnet + unduhan satu peer sekuensial (tanpa DHT/uTP/UPnP).
- `MagnetMark.swift` — ikon magnet digambar manual (SF Symbol `magnet` kosong di perangkat).
