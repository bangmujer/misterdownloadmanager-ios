# Downloads — unduhan

Mesin unduh dan semua sumber unduhan: `DownloadStore` (daftar + state),
`DownloadEngine` (multi-koneksi), `DownloadLiveActivity` (Live Activity),
`MediaMuxer`/`MediaEngine` (gabung + remux HLS), dan per layanan:
Terabox (`TeraboxClient`, `TeraboxView`), MEGA (`MegaClient`, `MegaView`),
torrent (`TorrentClient`, `TorrentPeer`, `MagnetMark`), debrid
(`DebridClient`), arsip + remote (`ArchiveAndRemote`), berbagi file
WiFi (`FileSharingView`).

Aturan: satu layanan = file client + view-nya sendiri; logika unduh
umum tinggal di `DownloadEngine`, bukan di client.
