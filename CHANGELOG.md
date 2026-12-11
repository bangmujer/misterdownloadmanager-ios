## [1.2.81] - 2026-12-12

- Perbaikan letak koma terkendala AVG (Swift, semua mesin pembaca): kalau bacaan apa adanya tidak cocok dengan AVG, semua penempatan koma dicoba dengan urutan digit dipertahankan dan dipilih kombinasi yang rata-ratanya cocok dengan AVG dalam toleransi pembulatan tampil — tanpa mengubah satu digit pun. Kasus perangkat 1.2.80 yang dibuktikan: "1056" + AVG 1,086 → 1,056. Digit yang hilang/rusak (885, 95,6/98,3, 7,775) tetap tidak cocok dan tampil apa adanya untuk koreksi manual; status baru "Cocok setelah perbaikan koma" di layar konfirmasi. Tidak ada perubahan bobot model.
- Guard aturan potong 3 digit arus: pemotongan hanya jalan kalau pemisah desimal memang ada di hasil baca — string tanpa pemisah ("1056"/"2694", koma hilang di bacaan model) ditampilkan apa adanya supaya dikoreksi manual, bukan dipotong diam-diam menjadi "105"/"269". Aturan tegangan (3 digit) tidak berubah.
- Pengambilan gambar kamera meter: fokus + exposure dikunci sesaat sebelum burst 5 frame supaya semua frame memakai setelan yang sama (sebelumnya AF/AE bisa berburu antar-frame di display LCD yang berkedip/ghosting); setelan kontinu dipulihkan saat sesi berhenti. Teks panduan ditambah "tahan HP tetap stabil". Jalur Site Photo/galeri tidak berubah. Geometri Acrel (3 baris) belum dikerjakan; bukti perangkat masih wajib.

## [1.2.80] - 2026-12-12

- Ganti bobot pembaca meter ke RowNet fmt_ft: fine-tune dari v9 seg_ft pada data bentuk baru (DDD,D; D,DDD kA; DD,D; 0DD,D; pemisah titik) — pemaksaan cetakan DD,DD hilang: tegangan 12/12 dan arus format baru 7/12 di 8 foto baru + Acrel (v9: 0/15 baris arus), tanpa kegagalan parse; holdout 5 foto lama 15/19 (v9: 16/19 — satu regresi digit rapuh foto2-B 49,61→49,64, sama seperti yang dibaca perangkat di piksel asli). Fase 2 strip nyata ditolak (13/19, hafalan tanpa generalisasi). Nama file cache kompilasi diganti ke fmt supaya install upgrade tidak memakai kompilasi v9 lama yang tersimpan.
- Aturan tampil/isi meter (Swift): tegangan hanya 3 digit depan; arus ber-integer 3 digit (mis. 954,6) hanya 3 digit depan tanpa koma/desimal; nol depan dibuang untuk arus (031,9→31,9); titik diterima sebagai pemisah desimal; cek AVG memakai toleransi sadar-skala + pengaman plausibilitas supaya baris Hz/label tidak mengoreksi fasa. Cek AVG tetap memakai nilai presisi penuh; pemotongan hanya tampil/isi. Paritas on-device wajib dibuktikan lewat uji perangkat (kA, tegangan, Acrel, foto ghosting/miring).

## [1.2.79] - 2026-12-12

- Auto Normal v13: "Baca meter" dari Site Photo kini memakai file asli walaupun input file halaman berada di luar kartu (satu input bersama `#cameraInput` untuk semua kartu) — simpanan file asli dicari juga di seluruh dokumen, tapi hanya dipakai kalau kartu yang dibaca punya pratinjau Site Photo; pembersihan simpanan juga menjangkau input di luar kartu, supaya foto lama tidak terbaca ulang di kartu lain. Seed v23. Perilaku lain v12 tidak berubah. Perbaikan ini menutup penyebab selisih baca Python-vs-perangkat yang dibuktikan lewat debug userscript: sebelumnya semua bacaan Site Photo jatuh ke pratinjau 1200x1600 yang digambar ulang canvas, bukan piksel asli.

## [1.2.78] - 2026-12-11

- Ganti bobot pembaca meter ke RowNet v9 (seg_ft): fine-tune dari v7 pada data sintetis arm kecerahan per-segmen, menang di validasi 5 foto nyata berbeda (13/20 baris tepat, akurasi karakter 85,9%, cek AVG 2/4; v7: 10/20, 79,8%, 1/4) — foto ghosting berat kini terbaca penuh. Parser v2, Vision pendapat kedua, konfirmasi + cek AVG + fallback AI tidak berubah. Nama file cache kompilasi diganti ke v9 supaya install upgrade tidak memakai kompilasi v7 lama yang tersimpan. Paritas on-device wajib dibuktikan lewat uji perangkat (foto ghosting + foto miring).

## [1.2.77] - 2026-12-11

- Layar Konfirmasi Meter kini menampilkan pemakaian token setelah baca AI: baris "Token AI" (total + masuk/keluar + token berpikir kalau dilaporkan provider) di bawah "Dibaca oleh", hanya untuk pembacaan AI dan hanya kalau provider melaporkannya — tidak pernah ditebak.

## [1.2.76] - 2026-12-11

- Auto Normal v12: simpanan file asli (`__mjrOriginalFiles`) dilepas otomatis begitu alur baca meter selesai — setelah "Isi ke Form" maupun setelah batal — supaya referensi file asli tidak menahan memori halaman. Yang dilepas hanya referensi di memori; berkas foto di galeri tidak disentuh dan upload terkompresi tidak terpengaruh. Seed v22. Perilaku baca v11 tidak berubah.

## [1.2.75] - 2026-12-11

- Perbaiki jalur baca meter dari Site Photo supaya OCR memakai piksel asli, bukan hasil kompresi upload: Gallery Unlock kini menyimpan file asli yang dipilih di `__mjrOriginalFiles` pada elemen input sebelum kompresi 1600px, dan Auto Normal v11 memakai file asli itu (data URL apa adanya, tanpa canvas 1600px) saat membaca foto kartu. Upload ke server tetap terkompresi seperti biasa; tanpa simpanan file asli, perilaku v10 tidak berubah. Seed v21 menyegarkan salinan bawaan Auto Normal yang masih murni ke v11.

## [1.2.74] - 2026-12-11

- Perbaiki layar hitam spinner yang tertinggal setelah tap "Isi ke Form"/"Batal" di sheet konfirmasi: `dismiss()` pada host hanya menutup sheet konfirmasi, bukan host itu sendiri — sekarang sheet ditutup dulu, lalu host di completion-nya. Pengisian form-nya sendiri sudah jalan sejak v1.2.71; yang macet hanya penutup alurnya. Tidak ada perubahan perilaku parser; Auto Normal tetap v10.

## [1.2.73] - 2026-12-11

- Perbaiki compile v1.2.72 yang gagal: deklarasi ulang `pitch`/`c0`/`hh` di `splitBandsGeo` (variabel loop pencarian masih hidup di scope yang sama) diganti nama lokal `refPitch`/`refC0`/`refHh`, dan batas loop `while` yang mencampur Double dengan literal `+ 1` dihitung dulu di luar loop supaya type-checker tidak kehabisan waktu. Tidak ada perubahan perilaku parser; Auto Normal tetap v10.

## [1.2.72] - 2026-12-11

- Integrasi pembaca meter model khusus digit tujuh segmen (RowNet CRNN v7 + parser geometri v2, dilatih hanya dari data sintetis; 5 foto nyata hanya validasi: 10/20 baris tepat, akurasi karakter 79,8%) sebagai mesin utama tombol "Baca meter". Vision tetap jalan sebagai pendapat kedua, dan layar konfirmasi + cek AVG tetap wajib sebelum angka diisi ke form. Model dibundel sebagai base64 (RowNet.mlmodel.b64, dari arsip v7) lalu dikompilasi CoreML saat pertama dipakai; paritas on-device belum terverifikasi dan harus dibuktikan lewat uji perangkat. Toggle di Pengaturan → Browser — Konten: "Baca meter pakai model 7-segmen" (mati = Vision saja). Tidak ada perubahan alur kamera/konfirmasi/pengisian form; Auto Normal tetap v10.

## [1.2.71] - 2026-12-11

- Perbaiki "Isi ke Form" meter yang tidak mengisi kolom: pengisian kini memakai native value setter + event input/change + blur dan memverifikasi baca-balik, dengan percobaan pemisah desimal sebaliknya (input type=number menolak koma); kartu yang diisi adalah kartu yang tombolnya diketuk (rujukan langsung, bukan cari ulang).
- "Baca meter" kini membaca langsung foto Site Photo yang sudah diunggah di kartu (dari input file / pratinjau / background-image), tanpa memotret ulang; kalau tidak ada foto, alur kamera seperti biasa. Auto Normal v10, seed v20.

## [1.2.70] - 2026-12-11

- Perbaiki error compile v1.2.69: `MeterPreviewView` tidak lagi `private` (dipakai sebagai parameter method internal di `MeterCameraHandle`). Tidak ada perubahan perilaku.

## [1.2.69] - 2026-12-11

- Baca meter dari foto (Auto Normal v9): tombol "Baca meter" di item arus/tegangan tiga fasa membuka kamera dengan bingkai pandu, mengambil 5 foto beruntun, dan membaca display dengan Vision on-device. Baris AVG hanya dipakai untuk pencocokan (termasuk koreksi digit yang mudah tertukar); AVG tidak pernah diisi ke form. Hasil selalu tampil untuk konfirmasi dan bisa diedit sebelum diisi ke kolom A/B/C. Kalau bacaan meragukan, tombol "Coba baca pakai AI" mengirim potongan display yang di-crop ke provider AI pengguna (kunci sendiri) — hanya kalau ditekan. Foto asli tidak diubah dan alur upload foto bukti tidak disentuh. Seed v19 me-refresh salinan builtin yang masih asli ke v9.

## [1.2.68] - 2026-12-10

- Menu browser kembali digeser ke samping seperti dulu: 5 kolom x 4 baris per halaman (20 item), TabView paging dengan titik-titik halaman, halaman terakhir yang kurang dari 4 sel meminjam dari halaman sebelumnya. Urutan item dan semua aksi tidak berubah.
- Rebrand header userscript: @namespace http://tampermonkey.net/ diganti https://mjr-dev.my.id dan ditambah @author mjr-dev di semua script yang punya header itu (Gallery Unlock v5, Auto Normal v8 iOS + Native). Seed v18 me-refresh salinan Auto Normal yang masih asli. Tidak ada perubahan perilaku script.

## [1.2.67] - 2026-12-10

- Auto Normal v8: khusus item arus tiga fasa, begitu ketiga kolom arus (A/B/C) terisi, panel hasil langsung tampil di dalam kartu — maks, min, rata-rata, rumus (Max - Min) / Total + substitusi angka, rasio persen, dan hasil desimalnya. Panel hanya tampilan, tidak menulis ke form. Item tegangan tidak disentuh. Seed v17 me-refresh salinan builtin yang masih asli ke v8.

## [1.2.66] - 2026-12-10

- Kembalikan kode ke keadaan v1.2.63 persis (Browser.swift byte-identik dengan commit be82a523) atas permintaan user — perbaikan lift dilanjutkan sendiri oleh user. Nomor versi naik ke 1.2.66 karena tag 1.2.63 sudah terbit; isi kodenya sama dengan 1.2.63.

## [1.2.65] - 2026-12-10

- Bar di atas pil kecil kembali seperti v1.2.63. Dua penyebab ditemukan di v1.2.64: (1) selektor pemindaian bar hanyut buta terhadap host YouTube — 'ytm-pivot-bar' tidak cocok dengan 'ytm-pivot-bar-renderer' dan querySelectorAll('div') tidak mencakup custom element — sehingga bar yang terlepas tidak pernah ditemukan lagi; kini dua fase (semantik + sapuan '*' saat sebuah bar pernah dipegang) dengan throttle 2 detik saat tidak ada bar di target. (2) Bar yang masih terhubung tapi sedang disembunyikan sementara (slide-away hide-on-scroll) ikut mengumpulkan vote lepas; kini ditahan pinnya tanpa vote, hanya node yang benar-benar dilepas halaman (isConnected false) yang rilis lewat vote, jadi perilaku lepas Vidio utuh. Pin umpan-balik dan pemulihan helper v1.2.64 tidak berubah. Berlaku umum ke semua web.

## [1.2.64] - 2026-12-10

- Perbaikan darurat + pemindaian bar hanyut. v1.2.63 ternyata kehilangan 5 fungsi pembantu (applyPinTransformIfChanged, barSignature, rememberLostBar, scanLostBars, relockKeptBars/scheduleScrollRelock) karena tambalan kodenya menimpa rentang yang salah — akibatnya discovery hit-test, sinkronisasi visual-viewport, dan relock scroll mati di build itu. Semua fungsi dipulihkan byte-identik dari v1.2.62 dan diverifikasi lewat audit kelengkapan fungsi; pin umpan-balik v1.2.63 tidak berubah. Tambahan: pemindaian bar hanyut — bar fixed bottom:0 yang menggantung ribuan px di bawah viewport (posisi natural hanyut scrollY/9) kini ditemukan lewat saringan offsetParent + klasifikasi isSlidBar saat tidak ada bar yang sedang duduk di target, supaya kasus normal (tab bar di atas pil besar) ikut terangkat tanpa mengubah kasus pil kecil yang sudah bekerja. Berlaku umum ke semua web.

## [1.2.63] - 2026-12-10

- Pin umpan-balik untuk bar bawah (akar masalah dari probe geometri user 15:29 WIT: posisi natural bar fixed bottom:0 hanyut seiring scroll — containing block 825,57px dan tepi atasnya bergeser scrollY/9, bawah kotak natural = 825,57 + scrollY/9 — sehingga SEMUA eff yang diukur dari posisi natural, termasuk cap v1.2.62, mewarisi hanyut itu dan lift-px tumbuh 761 -> 2457). Sekarang tanpa reset dan tanpa ukur cb untuk eff: pin baru = pin lama + selisih rect sekarang ke target 24px di atas pil, diverifikasi lewat pendaratan dengan fallback transform lalu top:auto seperti sebelumnya; kunci translate/transisi dan kompensasi visual-viewport tetap; kept-loop mengklasifikasi dari posisi natural lewat probe lepas-pasang pin dalam satu task tanpa paint, lalu pin dikembalikan utuh sebelum lift. Pengaman: rect tidak valid/NaN/zero-size mempertahankan pin lama (tidak menulis dari angka sampah), deadband ±0,5px mencegah dither. Berlaku umum ke semua web.

## [1.2.62] - 2026-12-10

- Kunci posisi bar bawah, lanjutan v1.2.61 (log NAV-DBG debug sendiri dari user 07:44 WIT: rect bar stabil di bawah tapi data-mjr-lift-px/bot membengkak 635 -> 2096 seiring scroll, rect melompat saat vv-scroll). Tiga akar: (1) pemindaian turunan mengukur konten sampai 1500px+ di bawah kotak bar sehingga eff membengkak — cb kini di-cap di bawah kotak bar sendiri (kotak menggantung jauh tetap memakai cb-nya); (2) transisi slide halaman membuat tiap penulisan pin meluncur (jitter ±15px) — transisi dikunci none selama bar diangkat dan dikembalikan utuh saat release; (3) regresi v1.2.61: sync visual-viewport menghilangkan kompensasi vvShift untuk bar moved=1 — dipulihkan lewat buildLiftedTransform di kedua cabang. Pin dua arah, !important, relock per-frame, dan lacak node pengganti dari v1.2.61 tetap.

## [1.2.61] - 2026-12-10

- Position lock untuk bar bawah (perbaikan laporan perangkat 06:18 WIT: bar YouTube melayang tinggi lalu hilang dari malam sampai sekarang di v1.2.60, bukan kadang-kadang). Penyebab: posisi alami bar itu scroll-linked ratusan px, lift hanya mendorong ke atas sehingga bar yang naturalnya di atas target dibiarkan mengambang, tulisan halaman per-scroll mengalahkan pin antar-pass, dan node pengganti hasil re-render tidak ditemukan discovery yang hanya hit-test titik bawah. Sekarang pin dua arah (bar terlalu tinggi ditarik turun ke target 24px di atas pil), ditulis !important dan diverifikasi lewat posisi pendaratan (bottom, lalu transform, lalu top:auto), kunci ulang per-frame saat scroll, dan node pengganti dilacak lewat tanda tag+class lalu diangkat lagi. Berlaku umum ke semua web.

## [1.2.60] - 2026-12-10

- Lift bar bawah dipin dari pengukuran alami (perbaikan laporan perangkat 03:54/03:57 WIT: bar YouTube melayang terlalu tinggi di tengah layar dan ikut naik sampai hilang saat scroll). Penyebab: rumus lama mengasumsikan tepi bawah isi bar selalu di bawah viewport, padahal pivot YouTube itu top-anchored (tulisan bottom diabaikan) dan digeser halaman lewat properti translate — jadi lift dihitung berlebih, penahan scroll membekukan nilai basi, dan bar tidak pernah benar-benar terpin. Sekarang eff dihitung dari tepi bawah isi alami sesudah reset + netralisasi translate ke target 24px di atas pil (pas di atas pil kecil saat navbar sistem hilang, pas di atas pil besar saat normal), penahan hanya bila posisi alami stabil, geseran translate halaman dinetralkan selama bar diangkat, dan pin diverifikasi tiap pass (bottom, lalu transform, lalu top:auto bila perlu). Berlaku umum ke semua web, bukan patch per situs.

## [1.2.59] - 2026-12-10

- Latar zona ruang tetap: material toolbar sistem (`.bar`, seperti Safari) — bukan putih polos dan bukan transparan kosong. Zona setinggi pil kecil di bawah halaman itu selalu punya latar toolbar yang menyesuaikan terang/gelap; pil melayang di atasnya. Tinggi strip sama dengan reservasi (konstan), tidak menerima sentuhan.

## [1.2.58] - 2026-12-10

- Ruang tetap untuk pil kecil (hybrid "pil seolah tab bar", pilihan perangkat 03:08 WIT setelah video Safari): halaman (web view + start page) dicadangkan ruang tetap setinggi footprint pil kecil di bawahnya, jadi web view berakhir di atas zona pil di semua kondisi chrome dan bar bawah web otomatis jatuh di atas pil kecil tanpa reflow saat pil menciut/mengembang. Saat pil besar, chrome menimpa halaman di atas zona itu dan lift script yang bekerja seperti sebelumnya. Tinggi pil diambil dari pengukuran bingkai saat menciut (fallback 44pt). Mencakup v1.2.57 (pil kecil turun ke 6pt) dan perbaikan JS v1.2.56, yang run-nya di-cancel sebelum rilis dan tidak pernah terinstal.

## [1.2.57] - 2026-12-10

- Pil kecil diturunkan eksplisit saat tab bar sistem disembunyikan (permintaan perangkat + screenshot 03:01 WIT: pil menimpa tengah tab bar YouTube). Asumsi v1.2.46 bahwa safe area mengecil dan pil turun sendiri terbukti salah di perangkat (log probe: pil tetap ~34pt di atas tepi bawah). Sekarang, saat opsi auto-hide tab bar nyala dan tab bar sedang sembunyi, padding bawah chrome jadi 6pt dari tepi bawah fisik (turun ~34pt); saat tab bar muncul, padding kembali penuh. Bingkai terukur mengikuti posisi baru, jadi clearance lift script menyesuaikan sendiri. Mencakup perbaikan v1.2.56 (run-nya di-cancel sebelum rilis; tidak pernah terinstal).

## [1.2.56] - 2026-12-10

- Tab bar web yang digeser halaman ke bawah (hide-on-scroll YouTube) kini tetap terangkat di atas pil: akar masalah dari log TABDBG-YT v1.5 + screenshot perangkat (bar di `bottom:0` ketimpa pil kecil, padahal script sempat `lift` lalu `release` 2x) — loop kept me-rilis bar begitu kotak alaminya menggantung di bawah viewport, dan `eff` tidak mengimbangi geserannya. Sekarang bar chrome (fixed/sticky/absolute) yang kegeser dipertahankan (`isSlidBar`, gerbang kotak tanpa gerbang bawah/isi) dan `lift()` menambah gantungan alami ke `eff`, supaya tepi bawah isi berakhir 24px di atas pil juga saat bar sedang kegeser; penahan scroll dilewati saat bar kegeser. Konten alur tetap lewat jalur rilis biasa. Berlaku umum semua web, tanpa perubahan Swift/native (pengukuran pil v1.2.55 sudah terbukti dari log: `pillTop` angka beneran).

## [1.2.55] - 2026-12-10

- Jalur ukur pil diperbaiki di akar masalahnya (terbukti dari log TABDBG-YT v1.5 build v1.2.54: `pillTop` tetap 0 meski force-push saat pil menciut sudah ada — nilai PreferenceKey `NavBarFrameKey` tidak pernah sampai ke handler, jadi guard ukur selalu gagal dan halaman hanya menerima default 0/120). Bingkai navbar kini dibaca lewat callback `NavBarFrameReader` langsung (onAppear + onChange frame, tanpa PreferenceKey) dan guard ukur tidak lagi bergantung pada pengiriman `WebViewFrameKey`; tiap perubahan bingkai langsung menanam geometri pil segar ke halaman, supaya tab bar web bisa ikut turun ke pil kecil saat scroll down. Tanpa perubahan JS lift.

## [1.2.54] - 2026-12-10

- Perbaikan tab bar YouTube (akar masalah terbukti dari log TABDBG-YT v1.5: script sempat `lift` pivot bar eff=124 lalu `release` dan `no bar at bottom` — kotak bar menggantung 88px di bawah viewport, shadow root tidak ada). Gerbang `isBottomBar` sekarang content-aware: kotak yang menggantung ≤200px di bawah viewport diterima kalau tepi bawah ISI yang kelihatan berada dalam slack dari tepi bawah layar; gerbang atas/tinggi/lebar tetap dari kotak. Berlaku umum untuk semua web, bukan patch khusus YouTube. Mencakup perbaikan build v1.2.53 (v1.2.53 tidak sempat rilis karena tersusul batch ini).

## [1.2.53] - 2026-12-10

- Perbaikan build v1.2.52 (gagal compile di Catalyst Intel + Native arm64, exit 65): file view forensik baru tidak punya `import` sama sekali di target iOS/Catalyst sehingga semua simbol SwiftUI tidak dikenal, dan semua struct view barunya `private` sehingga file lain tidak bisa melihatnya — sekarang `import Foundation/SwiftUI/UniformTypeIdentifiers` + struct view-nya internal di kedua file baru. Di Native, modifier `.autocapitalization` (khusus iOS) dihapus dari satu TextField, tinggal `.autocorrectionDisabled()`. Dua komputasi statistik (`slowest`/`largest`) ditulis ulang dengan loop eksplisit supaya compiler tidak kehabisan waktu. Tidak ada perubahan perilaku dari v1.2.52.

## [1.2.52] - 2026-12-10

- Panel panjang YouTube (Mix/playlist): akar masalah dari probe perangkat terkonfirmasi — daftar virtual YouTube tidak pernah punya overflow saat kotaknya pendek, jadi gerbang overflow tidak pernah meloloskan panel ke `spanPanelBoxTop`, sementara jalur sheet (`liftSheet`) menahan panel di `bottom: 158px`. Sekarang benih panel YouTube masuk tanpa gerbang overflow (konten mengisi kotak = bukti virtualisasi), dipertahankan selama direntangkan, dan `liftSheet` tidak lagi menulis ulang kotak yang sudah di-span.
- Tab bar web ikut pil (berlaku umum semua web): saat chrome menciut/mengembang karena scroll, geometri chrome kini diukur ulang dan didorong paksa ke halaman (`refreshChromeOverlap(force:)` dari `onChange chromeCollapsed`), supaya tab bar/navbar/floating bar web turun ke atas pil kecil saat scroll down dan kembali ke atas pil besar saat normal. Sebelumnya halaman hanya memakai nilai default terakhir (probe: `pillTop=0`).
- Menu browser: grid 5 kolom × 2 halaman diganti satu grid 3 kolom yang mengalir ke bawah dengan scroll vertikal; paging dan dot halaman dihapus, item "Alat" (lompat halaman) dihapus.
- Forensik ronde 1 (disetujui 3, 5, 6, 7, 8, 9, 10): tangkapan izin (geolokasi dibulatkan, clipboard tanpa isi, getUserMedia, notifikasi) + error halaman; diff baseline kini juga membandingkan header (nama saja) dan hash body per endpoint; mode Linimasa (daftar per filter tetap ada); filter GraphQL + bagian Pola di statistik; pencarian frame WebSocket (termasuk arah); rule rekam-otomatis per host; sesi bernama per host. Batas jujur: sesi hanya di memori, hilang saat force-kill; item 1 (redaksi ekspor) dan 2 (persistensi disk + hash) tidak dibangun.
- Forensik ronde 2 (11 item): log navigasi SPA + postMessage (tipe/ukuran saja) + submit form (nama field saja); tulis cookie/storage live (nama + atribut/panjang saja); watchdog integritas hook; hook WebGL/Audio live (nama panggilan saja); bandingkan dua event; pohon JSON + payload JWT lengkap (klaim sensitif disamarkan); filter lanjutan (kelas status/method/durasi) + pencarian lintas-host; tandai + catatan per event; jeda/lanjut + penghitung event terbuang karena cap; impor HAR (sesi hanya-baca, replay mati) + ringkasan AI dari agregat teredaksi saja; log chain-of-custody append-only di Application Support (tamper-evident, bukan tamper-proof).
- JS lift + kedua hook forensik tervalidasi `node --check`; tidak ada backslash di literal JS.

## [1.2.51] - 2026-12-09

- Panel panjang YouTube (Mix/playlist, `ytm-engagement-panel`): dua gerbang di lift script yang bisa mem-veto panel dalam keadaan di screenshot 23:37 (daftar terpotong ~62% layar, area putih kosong di bawahnya) diperbaiki. (1) `panelIsFullscreen` kini menuntut kotak pembawa kelas `is-fullscreen` benar-benar menutupi viewport, jadi wadah PiP/miniplayer yang membawa kelas itu tidak lagi membuat panel dilepas tiap pass. (2) Benih panel YouTube kini lewat gerbang masuk longgar tanpa pita ujung-bawah yang sempit; panel yang YouTube render pendek tetap masuk dan direntangkan lewat `spanPanelBoxTop` sampai pil browser. Leluhur dan situs lain tetap lewat gerbang ketat. JS lift tervalidasi `node --check`. Perilaku panel fullscreen sungguhan dan panel setengah dipertahankan.

## [1.2.50] - 2026-12-09

- Perbaikan build: v1.2.49 gagal compile di target Catalyst (IPA + DMG, Native hijau) karena satu baris di prompt izin kamera/mikrofon memakai `session` tanpa `self.` eksplisit di dalam closure `Task` yang bersarang di closure `[weak self]` — Swift menuntut capture eksplisit di situ. Sekarang `self.session.pendingMediaPermission`. Error escape v1.2.47/48 sudah tidak muncul lagi. Tidak ada perubahan perilaku.

## [1.2.49] - 2026-12-09

- Perbaikan build: v1.2.47 dan v1.2.48 gagal compile di semua target karena satu baris regex JS baru (dialog guard `isDialogLike`) memakai `\s` tunggal di dalam literal string Swift `"""` — Swift membacanya sebagai escape sequence tidak valid. Sekarang ditulis `\\s` seperti regex lain di literal yang sama. Tidak ada perubahan perilaku selain build yang jalan lagi.

## [1.2.48] - 2026-12-09

- Cakram Back ("<") ditampilkan lagi di floating navbar browser atas permintaan user, membalik penghapusan di 1.2.44: cakram kaca 44pt di kiri pil alamat, hanya saat chrome expanded (collapsed tetap pil kecil). Ketuk untuk mundur (redup kalau tidak bisa mundur), tekan lama untuk membuka sheet riwayat-mundur; menu "Riwayat Mundur" tetap ada.

## [1.2.47] - 2026-12-09

- Perbaikan sekaligus dari audit source code menyeluruh (121 temuan, 3 isu Critical unik): Zip Slip di impor ekstensi ditutup (jalur aman + tolak symlink + batas ukuran), probe unduhan tidak lagi menahan seluruh berkas di RAM, hapus unduhan di Mac native kini minta konfirmasi, error HTTP 403 latar tidak lagi dibaca sebagai jeda, validasi Range/206 mencegah segmen tercampur, nama berkas sama tidak lagi berbagi `.part`, checksum gagal mengkarantina berkas, agen AI minta izin sebelum tool yang mengubah (dan hasil storage/jaringan/HTML disunting), simpan login hanya dari frame utama + host cocok, halaman remote lolos dari injeksi lewat nama berkas, server remote berhenti saat app di background, izin kamera/mikrofon per origin, dialog JS diantrekan, HLS mengikuti master playlist + retry segmen, torrent dibatasi/dtimeout/diresume per piece, state disimpan lossy + terdebounce, dan puluhan perbaikan UX kecil (menit scheduler, konfirmasi hapus, riwayat-mundur lewat menu, slider skala antarmuka yang tidak berfungsi dihapus). Perilaku Bening yang sudah dihapus di 1.2.46 tidak dikembalikan; panel YouTube + sembunyikan tab bar tetap ada.

## [1.2.46] - 2026-12-09

- Fitur Bening dihapus total atas permintaan user (kaca bening membiaskan isi halaman sampai sakit mata): picker Liquid Glass + slider "Tingkat buram Bening" hilang dari Pengaturan → Tampilan, tab bar kustom kaca bening gaya Swifgram + scrub-nya + cakram Tools terpisah dihapus dari aplikasi, dan pil/cakram chrome kini selalu memakai kaca bawaan iOS (.regular) — tab bar memakai TabView sistem di semua mode, termasuk scrub gelembung bawaan sistem. Field simpanan lama (glassStyle/glassFrost) diabaikan saat decode, jadi install lama aman. Yang TETAP ada sesuai permintaan: panel panjang YouTube setinggi HP (spanPanelBoxTop di lift script, tidak berubah) dan opsi sembunyikan tab bar saat scroll (Pengaturan → Browser → Gestur, bekerja lewat TabView sistem sejak 1.2.45). Clearance/dock otomatis dan drop pil khusus Bening ikut terhapus karena TabView sistem yang mengatur inset-nya.

## [1.2.45] - 2026-12-09

- Sembunyikan tab bar saat scroll kini benar-benar jalan di Reguler: di 1.2.42–1.2.44 modifier `.toolbar(.hidden, for: .tabBar)` menempel di TabView itu sendiri dan diabaikan sistem, sehingga tab bar Reguler tidak pernah sembunyi; sekarang modifier-nya menempel di tiap halaman tab (pola yang didokumentasikan), dengan nilai yang sama — sembunyi hanya di tab Browser saat scroll ke bawah, tab lain selalu tampil. Bening tidak berubah.

## [1.2.44] - 2026-12-09

- Pil kecil ikut turun ke tepi bawah saat tab bar disembunyikan (khusus Bening + opsi sembunyikan-tab-bar nyala): sebelumnya tab bar meluncur turun tapi pil tetap di posisi semula karena inset layout tidak berubah; sekarang padding bawah chrome dikurangi sebesar tinggi layout chrome bawah yang terukur, jadi pil kecil duduk di tepi bawah seperti tanpa tab bar, dan begitu tab bar muncul lagi pil naik ke posisi semula di atas tab bar — dengan spring yang sama dengan pil menciut. Di Reguler tidak ada perubahan (tab bar sistem yang sembunyi sudah mengecilkan safe area, pil turun sendiri).
- Tombol Back (cakram "<" di kiri pil, yang tampak mengambang di samping tab Unduhan) dihapus dari floating navbar iPhone/iPad atas permintaan user. Mundur tetap bisa lewat geser tepi / shortcut keyboard / navbar Mac; sheet riwayat-mundur tetap ada di kode dan bisa diekspos lagi lewat menu kalau dibutuhkan.

## [1.2.43] - 2026-12-09

- Perbaikan crash saat aplikasi dibuka di 1.2.42 (force close <1 detik setelah launch, EXC_BAD_ACCESS di stack guard, log menunjukkan resolusi metadata Swift berekursi puluhan tingkat di decodeMangledType — persis crash v1.2.30): lapisan modifier yang ditambahkan 1.2.42 di inset bawah Bening (ukur tinggi + preference + environment + animasi sembunyi) membuat tipe generik body ContentView terlalu dalam dan meluap stack saat render pertama. Sekarang isi inset Bening dan baris kapsul/disc dibungkus AnyView, dan kelima halaman di TabView Reguler juga dibungkus AnyView — pola yang sama dengan perbaikan v1.2.31 — supaya komputasi metadata terpecah jadi bagian-bagian kecil. Tidak ada perubahan perilaku: semua fitur 1.2.42 (clearance otomatis, panel YouTube setinggi HP, opsi sembunyi tab bar, slider buram) tetap sama.

## [1.2.42] - 2026-12-09

- Mode Bening, clearance bawah otomatis: tinggi chrome bawah (mini player + kapsul tab bar + padding) kini diukur tiap layout dan dipakai sebagai clearance untuk kontrol bawah di dalam aplikasi — dock edit Unduhan (jumlah dipilih/Hapus/Batal) dan bar "Pindahkan" di File Saya otomatis terangkat di atas kapsul, termasuk saat mini player muncul/hilang. Sebelumnya dock Unduhan tertutup kapsul karena inset bawah di dalam tab tidak menumpuk dengan inset tab bar. Komposer AI sudah memakai clearance terukur sendiri dan tidak diubah. Reguler tidak berubah.
- Panel panjang YouTube (Mix/playlist) kini otomatis setinggi HP: saat panel sudah mengembang dan diam, kotaknya direntangkan dari status bar (atas layar) sampai pil browser — tingginya dihitung dari tinggi viewport saat itu dan posisi pil dari native, bukan angka tetap. Panel setengah, panel fullscreen YouTube, dialog, dan panel yang sedang digeser tidak disentuh; semua nilai asli dikembalikan saat panel menutup.
- Opsi baru di Pengaturan → Browser → Gestur: "Sembunyikan tab bar saat scroll ke bawah" (default mati). Saat nyala dan di tab Browser saja, tab bar meluncur turun dan menghilang saat halaman di-scroll ke bawah, lalu muncul lagi saat scroll ke atas — sinyal dan ambang yang sama dengan pil chrome yang menciut. Di tab lain tab bar selalu tampil. Berlaku untuk mode Bening dan Reguler.
- Opsi baru di Pengaturan → Tampilan: slider "Tingkat buram Bening" (hanya saat gaya Bening dipilih). Geser ke kanan untuk menambah lapisan buram tipis di atas kaca bening pil chrome, kapsul tab bar, dan cakram Tools supaya labelnya lebih mudah dibaca; 0% tetap bening penuh seperti sekarang. Kartu dan sheet tetap kaca reguler.

## [1.2.41] - 2026-12-09

- Perbaikan scrub tab bar di mode Bening yang sesungguhnya: di 1.2.39/1.2.40 commit-nya membaca segmen terakhir dari @State lewat closure gesture yang menangkap nilai awal saat jari mulai menekan — highlight-nya pindah, tapi yang dibaca saat jari diangkat tetap kosong, jadi tab tidak pernah pindah (dikonfirmasi di 1.2.40). Sekarang segmen terakhir disimpan di pelacak berbasis class yang dipegang @StateObject dan dibaca segar saat jari diangkat; gesture-nya juga diubah ke simultaneousGesture supaya tekan lama tidak dikalahkan Button di dalam kapsul. Ketukan biasa tetap jalan. Reguler tidak berubah.

## [1.2.40] - 2026-12-09

- Tab bar Bening disamakan tebalnya dengan TabView sistem (Reguler): ikon tab 20pt tanpa bobot menjadi 24pt semibold, label yang tidak dipilih dari regular menjadi medium, ikon cakram Tools juga 24pt semibold. Nama ikon dan labelnya memang sudah sama sejak v1.2.33; yang beda hanya cara gambarnya. Tools tetap cakram tanpa label. Reguler tidak berubah.

## [1.2.39] - 2026-12-09

- Perbaikan scrub tab bar di mode Bening: lensa dan highlight-nya sudah mengikuti jari, tapi tab tidak pernah pindah saat jari diangkat — handler lepasnya membaca lokasi dari nilai drag sequence yang berakhir, yang tidak membawa lokasi terakhir. Sekarang tab yang di-commit adalah segmen terakhir yang disorot selama geser (nilai drag tetap dipakai sebagai fallback). Pil kecil host di Bening diturunkan 6pt lagi (total 12pt). Reguler tidak berubah.

## [1.2.38] - 2026-12-09

- Khusus mode Bening: pil kecil host (keadaan chrome menciut) diturunkan 6pt lagi supaya tidak mepet ke kartu di atasnya. Hanya pil kecilnya yang bergerak — pil besar, tombol back, dan tombol titik tiga tidak berubah; Reguler tidak berubah.

## [1.2.37] - 2026-12-09

- Penurunan khusus mode Bening, lanjutan v1.2.34: navbar bawah (tab bar kustom + tombol Tools) dan chrome browser (pil besar, pil kecil, tombol back, tombol titik tiga) diturunkan 6pt lagi — total 12pt dari v1.2.33 — supaya lebih mepet ke tepi bawah layar. Reguler tidak berubah; tinggi inset tidak berubah, jadi clearance konten dan lift menyesuaikan sendiri.

## [1.2.36] - 2026-12-09

- Perbaikan akar scroll halaman yang membeku (semua situs, kedua mode): `fixDrawerTop` di lift script mengira wadah konten halaman biasa sebagai panel drawer dan menggesernya dengan margin-top sebesar jarak scroll — dokumen tumbuh secepat scroll (`scrollHeight - scrollY` konstan di log perangkat), jadi konten di layar kelihatan beku. Sekarang koreksi margin-top hanya berlaku untuk panel yang posisinya tidak ikut scroll dokumen (dirinya atau ancestor-nya `position:fixed`, seperti dialog GitHub v1.2.27); wadah konten alur normal tidak pernah digeser, dan panel yang sudah telanjur digeser dipulihkan dalam dua pass. Guard v1.2.35 (badai ukur-dorong) tetap dipertahankan — badai itu nyata, tapi bukan mekanisme beku ini.

## [1.2.35] - 2026-12-09

- Perbaikan scroll halaman yang tersendat sampai seperti beku saat digeser (kedua mode, semua situs — bukan salah situsnya): rantai ukur-dorong chrome tidak lagi jalan tiap frame animasi. `refreshBottomInset()` kini hanya meng-assign kalau nilainya berubah >0,5pt (guard yang sama sudah ada di `refreshChromeOverlap`); `didSet` `bottomScrollInset` hanya meneruskan kalau nilainya benar-benar berubah (didSet Swift jalan walau nilai yang di-assign sama); `pushBottomBarLift` hanya mengevaluasi JavaScript kalau nilai lift/pill untuk webView itu berubah >0,5pt sejak dorongan terakhir (dorongan kedua sesudah install script tetap dipaksa seperti semula). Sebelumnya, tiap frame spring 0,5 detik saat chrome flip karena scroll memicu tulis ulang inset semua tab + kirim JavaScript berulang di tengah scroll. Tidak ada perubahan perilaku lift, chrome, atau tab bar — hanya badai yang dipangkas.

## [1.2.34] - 2026-12-09

- Perbaikan khusus mode Bening (Reguler tidak berubah): (1) Scrub tab bar kustom — tekan lama 0,3 detik lalu geser kiri/kanan: lensa kaca (84pt, glassEffect .regular) mengikuti jari terus-menerus, gelembung seleksi berpindah antar segmen dengan haptic tiap pindah, tab baru dipilih saat jari diangkat; ketukan biasa tetap lewat Button (pendekatan visual, bukan mesin scrub TabView sistem). (2) Kolom Search tab Unduhan dipaksa ke laci navigation bar dan selalu tampil di Bening, karena penempatan otomatis iOS 26 menaruhnya di zona kapsul tab bar sehingga placeholder-nya menembus kaca bening. (3) Composer chat tab AI diparkir di atas kapsul di Bening (iPhone): padding bawah mengikuti inset bawah safe area terukur + 8pt (lantai 107pt), karena ZStack + safeAreaInset tidak mengecilkan tinggi VStack kolom seperti TabView. (4) Bar tab kustom diturunkan 6pt (offset visual) dan chrome browser — pil besar, pil kecil, tombol back, tombol titik tiga — diturunkan 6pt (celah 6pt di atas inset bawah dihapus), keduanya hanya di Bening; bingkai chrome terukur ikut bergeser sehingga clearance lift menyesuaikan sendiri.

## [1.2.33] - 2026-12-09

- Pilihan Liquid Glass di Pengaturan → Tampilan (Bening/Reguler), berlaku untuk pil chrome dan tab bar iPhone sekaligus: field baru `glassStyle` di BrowserSettings (default Reguler, sesuai v1.2.32; install lama ikut default ini), helper `mjrGlassCapsule`/`mjrGlassDisc` kini membaca gaya lewat EnvironmentKey yang ditanam ContentView dari pengaturan (kartu/panel/sheet sengaja tetap `.regular`). Reguler = TabView sistem seperti v1.2.32. Bening = tab bar kustom gaya Swifgram: empat tab (Unduhan, Browser, AI, File Saya) dalam satu kapsul kaca bening + tombol Tools terpisah sendiri sebagai cakram kaca 52pt di kanan kapsul; gelembung seleksi menggeser antar tab lewat `matchedGeometryEffect` + spring, jadi kedua mode punya morph/gelembung seleksi. Cabang kustom memakai kembali ZStack lima tab + `AnyView` dari v1.2.31 (state tiap tab dipertahankan). Mengganti gaya tab bar memuat ulang halaman browser yang sedang dibuka. Hanya iOS 26+; di iOS lama fallback material tidak berubah.

## [1.2.32] - 2026-12-09

- Tab bar iPhone kembali ke TabView sistem (revert v1.2.28/v1.2.31): tidak ada API publik untuk memaksa kaca TabView sistem menjadi `.clear`, dan bar kustom tidak bisa meniru morph/gelembung seleksi sistem. Bar sistem kembali memakai kaca `.regular` bawaan iOS 26+ (lebih susu, bukan bening seperti pil chrome), efek morph/long-press scrub kembali, dan MiniPlayer kembali lewat `safeAreaInset` di TabView. Helper bar kustom (`customTabBar`/`tabBarButton`) dan ZStack lima tab + `AnyView` dihapus — kode iPhone kembali persis seperti v1.2.27. Tidak ada perubahan perilaku lain (perbaikan kontrol player dobel v1.2.29, drawer v1.2.27, dan lift v1.2.26 tetap).

## [1.2.31] - 2026-12-09

- Perbaikan crash saat aplikasi dibuka di v1.2.30: kelima tab yang dimuat sekaligus dalam satu ZStack membentuk tipe generik gabungan yang terlalu dalam, sehingga resolusi metadata Swift di thread utama meluap melewati stack guard pada render pertama (EXC_BAD_ACCESS di log crash perangkat). Setiap halaman tab kini dibungkus `AnyView` supaya tipe ZStack tetap dangkal; tab bar kaca bening dan semua tab tetap terpasang (state tiap tab dipertahankan), tidak ada perubahan perilaku lain.

## [1.2.30] - 2026-12-09

- Perbaikan build v1.2.28/v1.2.29 yang gagal compile: sisipan helper tab bar kaca bening di v1.2.28 tanpa sengaja memisahkan atribut `@ViewBuilder` dari `detailView` (atributnya tertinggal di atas helper baru), sehingga cabang switch/if di `detailView` tidak bisa disatukan tipenya ("branches have mismatching types"). Atribut + komentar dokumentasi dikembalikan ke `detailView`; tidak ada perubahan perilaku dari v1.2.29 (perbaikan kontrol player dobel dan tab bar kaca bening tetap).

## [1.2.29] - 2026-12-09

- Kontrol player dobel di YouTube diperbaiki: sapuan pembersih di script Terabox (jalan di semua situs) tidak lagi memaksa kontrol native ke video yang halamannya sudah punya kontrol sendiri — kontrol native WebKit menumpuk di atas kontrol kustom halaman (dua scrubber + dua penanda waktu). Aturan umum tanpa cek host: wadah bernama player/control yang berisi tombol terlihat dianggap UI kustom, kontrol native dimatikan/dicabut (sembuh tanpa reload); video polos tanpa UI kustom tetap mendapat kontrol native.

## [1.2.28] - 2026-12-09

- Tab bar bawah iPhone kini kaca bening kustom (`mjrGlassCapsule`, `.clear` di iOS 26+) supaya serasi dengan pil chrome, menggantikan TabView sistem yang kacanya tidak bisa dipaksa bening. Kelima tab tetap terpasang (state tiap tab, termasuk WebView browser, tidak hancur saat pindah tab); inset konten tetap lewat safeAreaInset. Efek morph/gelembung seleksi TabView sistem hilang — itu taruhan yang disetujui. Perilaku drawer `fixDrawerTop` v1.2.27 tidak berubah.

## [1.2.27] - 2026-12-09

- Perbaikan posisi drawer/dialog GitHub: panel drawer yang puncaknya melewati tepi atas viewport (dialog sidebar releases GitHub dipusatkan di dalam backdrop yang lebih pendek dari viewport, top -115px) kini digeser turun lewat margin-top sampai puncaknya 0. Koreksi umum di jalur drawer lift script (`fixDrawerTop`), ditegaskan tiap pass dan dipulihkan saat panel dilepas; padding bawah drawer tidak berubah.

## [1.2.26] - 2026-12-09

### Fixed
- Bar bawah tidak terangkat di halaman yang wadah kontennya berlatar opak (MyTelkomsel Basic: navbar Home/Beli Paket/Akun + footer "Pilih metode pembayaran" tertutup pil, kecuali di posisi scroll tertentu): `pointCovered` di lift script menganggap konten halaman biasa di titik terangkat sebagai "penutup" dan mem-veto lift selamanya. Kini penutup hanya dihitung dari lapisan overlay (position fixed/absolute/sticky); konten static/relative bukan penutup. Panel/sheet/dialog sungguhan (semuanya fixed) tetap memicu perilaku covered-bar v1.2.13, termasuk panel playlist YouTube.

## [1.2.25] - 2026-12-09

### Changed
- Pil alamat dan tombol bundar chrome kini kaca bening: `mjrGlassCapsule`/`mjrGlassDisc` memakai `glassEffect(.clear)` di iOS 26+ (sebelumnya `.regular`), dan tanpa latar material di iOS lama (hanya garis sorot + bayangan) — isi halaman, termasuk item playlist YouTube, langsung kelihatan menembus pil di panel kecil maupun besar. Kaca sheet (`.regular`), kartu/panel, dan cakram destruktif tidak diubah.

## [1.2.24] - 2026-12-08

### Fixed
- Pil alamat terlalu tinggi: padding vertikal 11pt + tombol reload/stop 44pt (area ketuk v1.2.21) membuat pil setinggi ~66pt. Padding vertikal kini 3pt, pil jadi ~50pt — area ketuk 44pt tombol reload/stop tetap dipertahankan, pil kecil (collapsed) tidak diubah.

## [1.2.23] - 2026-12-08

### Fixed
- Build v1.2.22 gagal kompilasi (ambiguous use): definisi mjrGlassCard/mjrGlassPanel ganda — salinan di DesignSystem.swift yang sudah dipindah ke MJRGlass.swift lewat web editor (commit 34407393) ikut ter-push lagi dari checkout lokal yang belum sinkron. Perbaikan: hapus kedua salinan dari DesignSystem.swift; satu-satunya definisi kini di MJRGlass.swift (milik semua target iOS/Catalyst, guard iOS 26/macOS 26), dan file MJRGlass.swift ikut tersinkron ke checkout lokal. Helper mjrSheetGlass tetap di DesignSystem.swift. Target Mac native tidak kena (memakai salinan sendiri di NativeDesign.swift, tidak meng-compile kedua file itu).

## [1.2.22] - 2026-12-08

### Changed
- Liquid Glass iOS asli kini di semua sheet aplikasi: helper baru mjrSheetGlass (glassEffect .regular di iOS 26+, material tipis di iOS lama, latar presentasi transparan) dipakai menu bawah, Pengaturan, DevTools, Riwayat, Bookmark, unduhan, AI, Perkakas, forensik, dan semua sheet lain — latar sheet kini membiaskan tampilan di belakangnya, bukan slab susu bawaan sistem. Isi List/Form tetap memakai latar sel bawaannya supaya teks panjang tetap terbaca; kaca .regular (bukan .clear) supaya label tetap terbaca di atas halaman web apa pun. Isi halaman web sendiri tidak diubah; alert/dialog sistem, share sheet, dan pemutar video tetap bawaan sistem.

## [1.2.21] - 2026-12-08

### Fixed
- Panel playlist YouTube fullscreen kini dilepas ke YouTube sendiri (terdeteksi dari kelas is-fullscreen + scroller di atas viewport) supaya header, tombol X, dan handle kembali terlihat dan panel bisa ditutup; extension aktif lagi saat panel kembali setengah. Panel yang sedang digeser/dianimasikan tidak lagi ditulis ulang tiap pass, jadi pembukaan panel kecil lebih mulus.
- Tombol reload/stop di pil alamat kini punya area ketuk 44pt, supaya tidak lagi susah ditekan atau salah kena kolom alamat.

## [1.2.20] - 2026-12-08

### Added
- Auto Normal v7: item Terminal kabel PLC (PLC接线端子, kartu ke-7) kini ikut terisi otomatis 27 °C pada kolom bacaannya, gabung dengan aturan Auto Normal yang sudah ada (lampu 0, frekuensi 50, suhu terminal kabel 27). Hanya mengisi kolom yang masih kosong; salinan builtin lama di-refresh lewat seed v16 supaya instalasi upgrade ikut dapat v7. Tidak ada perubahan perilaku lain.

## [1.2.19] - 2026-12-08

### Fixed
- Build Mac native (run #135/#136/#137 gagal, exit 65, kedua job): hanya dua error Swift. (1) `mjrGlassCard`/`mjrGlassPanel` tidak dikenal target native karena helper kaca hanya ada di DesignSystem iOS — ditambahkan versi macOS-nya di NativeDesign.swift (glassEffect asli di macOS 26+, fallback material di bawahnya), tanpa menyentuh file iOS. (2) `NativeFilesView` gagal type-check karena satu ekspresi `body` terlalu besar — body dipecah ke sembilan properti terpisah tanpa mengubah tampilan. Tidak ada perubahan perilaku iOS/Catalyst.

## [1.2.18] - 2026-12-08

### Fixed
- Panel playlist YouTube: area putih kosong di bawah baris terakhir saat panel diam. Penyebabnya daftar virtual YouTube hanya melukis baris di dalam jendela scroller-nya dan jendela itu baru diperbarui saat ada event scroll asli; event scroll sintetis v1.2.17 diabaikan. Kini begitu tinggi scroller stabil di nilai baru, posisi scroll digeser 1px lalu dikembalikan di frame berikutnya (geseran tepercaya, bersih, sekali per ukuran) sehingga daftar melukis ulang baris sampai bawah layar. Tidak ada perubahan pil, morph, atau PiP.

## [1.2.17] - 2026-12-08

### Fixed
- Panel playlist YouTube setengah: kotak sheet-nya sendiri (`ytm-engagement-panel`) kini ikut memanjang sampai bawah layar HANYA saat setengah, sehingga background panel berlanjut sampai navbar dan item tidak lagi melayang di atas konten halaman yang teredup; saat panel penuh, kotak sheet di-restore agar geometri fullscreen milik YouTube tidak diganggu. Daftar virtual yang telat melukis baris setelah tinggi scroller berubah kini dipancing ulang lewat event scroll. Tidak ada perubahan pil, morph, atau PiP.

## [1.2.16] - 2026-12-08

### Fixed
- Panel playlist YouTube setengah: extension scroller tidak pernah jalan karena `isPanelDialog` mem-veto wrapper begitu ancestor-nya (`ytm-engagement-panel`) ditandai lift script sendiri sebagai sheet/dialog saat panel meluncur masuk. Penanda lift kini tidak lagi dicek di jalur panel; dialog sungguhan tetap dikenali lewat role, aria-modal, tag DIALOG, dan teks notice. Panel setengah kini memanjang sampai bawah layar seperti panel penuh; tidak ada perubahan pil, morph, atau PiP.


## [Unreleased]

### Added

- Automatic install script for the native Mac app (Bodhi 2026-12-07): `install-mjr-browser-native.sh` — downloads the latest native DMG, copies MJR Browser Native to Applications, clears the quarantine attribute, and opens the app. Architecture is auto-detected (`uname -m`) with `--arm` / `--intel` to choose explicitly.

- Gestures & keyboard shortcuts (Bodhi 2026-12-07): swipe the address pill left/right to switch browser tabs (new `gesturePillTabSwipe` toggle, on by default); the gesture toggles moved out of the AdBlock & Ekstensi panel into Settings → Browser → Gestur, where they are easier to find (the DevTools-button toggle already lived there, so it is not duplicated). iPad/iPhone hardware keyboards get the full shortcut set — Cmd+N new download, Cmd+J Downloads, Cmd+, Settings, Cmd+1…5 switch app tabs, Cmd+Shift+B sidebar — and Cmd+Option+Left/Right switches browser tabs (Chrome-style; Cmd+1…5 already switch app tabs, so numbers are not used for browser tabs). Native Mac: Cmd+R reload, Cmd+L focus address bar, Cmd+[ / ] back/forward (DevTools Cmd+Option+I already existed), plus tab shortcuts now that tabs exist (slice 3, same release): Cmd+T new tab, Cmd+W close tab, Cmd+Option+Left/Right switch tabs.

- Mac native — Downloads window (Bodhi 2026-12-07): toolbar button (or Cmd+J) opens a table of all downloads from the native intake — name, progress, speed, status — with status filter, search, sorting, pause/resume/retry, open file, show in Finder, and remove. The list refreshes live while the window is open. Note: removing a download also deletes its file (the intake's remove behaviour).

- Mac native — browser tabs (slice 3): tab bar above the toolbar (one `CefPage` per tab, favicon + title per tab, close button per tab, `+` for a new tab); the address bar follows the active tab (including link clicks in the page, without clobbering text being typed); back/forward/reload act on the active tab and disable when there is no history; popups (`window.open` / `target=_blank`) open as new tabs; closing the last tab opens a fresh tab instead of closing the window; translate state is now per tab. Tab keyboard shortcuts: Cmd+T new tab, Cmd+W close tab, Cmd+Option+Left/Right switch tabs.

- Mac native — userscripts (slice 3): import your own `.user.js` / `.js` files (Greasemonkey metadata: `// @match`, `// @exclude-match`, `// @run-at`, `// @noframes`) from the `curlybraces` toolbar button; scripts are injected into every new tab and can be enabled/disabled/deleted from the sheet. Bundled "Lewati Timer" (the same v1.0.75 timer-bypass JS as iOS: 50x virtual clock + link resolver, mode + auto-click Get Link toggles, on by default like iOS). Changes apply to new tabs; open tabs need a reload.

- Mac native — AdBlock (slice 3): the same Ghostery rules as iOS (7 `ghostery-rules-*.json` files, ~135k rules) are translated to a `CefRequestFilter` on the default CEF profile — network requests to tracker/ad hosts are blocked with `ERR_BLOCKED_BY_CLIENT`, toggleable from the shield toolbar button (on by default like iOS). Honest coverage: 100% of block/ignore network rules are now enforced (111,590/111,590 — host-indexed plus the 4-gram substring index for rules without a host literal, see the two bullets below), and the 22,967 `css-display-none` cosmetic rules are now injected as stylesheets (see below). No over-blocking: the host index is only a pre-filter; the final decision always runs the full rule regex + resource-type + load-type + if/unless-domain checks.

- Mac native (Chromium) — AdBlock hostless rules (Bodhi 2026-12-07): the 2,458 Ghostery block/ignore rules without a host literal (mostly tracking-parameter and ad-path patterns like `&rb=&uuid=`, `?adid=`, `-ads-manager/`) are now enforced through a 4-gram substring index (rarest gram per literal run, full regex + rule conditions still decide, ignore-previous-rules still wins), plus a 2-rule scan list for patterns with no usable gram (block-all third-party pings, popup rule for piracy-proxy domains). Network-rule coverage is now 111,590/111,590 (100%); the 22,967 css-display-none cosmetic rules are injected as stylesheets by the cosmetic filter (next bullet).

- Mac native — filter kosmetik AdBlock / css-display-none (Bodhi 2026-12-07): 22,967 aturan kosmetik Ghostery (13,638 generik + 9,329 per-domain, 7,258 domain) disuntik ke tiap tab sebagai stylesheet — elemen iklan disembunyikan di halaman, termasuk di dalam shadow root; scoping if-domain/unless-domain mengikuti semantik WebKit. Hanya main frame (iframe tidak disuntik); toggle on/off tersimpan tapi belum ada tombol toolbar.

- Mac native — My Files, AI, Tools (slice 4, Bodhi 2026-12-07): three toolbar buttons in the native browser open them as sheets. My Files is a Finder-style browser over Downloads (~/Downloads, where native downloads land), Documents, Library, Caches, and tmp — folder navigation, sort, in-folder search, largest files, favorites, Get Info, text/plist/hex/SQLite editors, ZIP compress/extract, backups-before-delete with Recently Deleted, and Quick Look; file import uses NSOpenPanel. AI is a ChatGPT-style chat (sessions + projects, streaming answers, token usage, file/photo attachments, image generation for ChatGPT, Markdown export) with the same providers as iOS (Gemini, ChatGPT, Claude, Balitech, Custom) and API keys in the Keychain. Tools ships API Tester (method/URL/headers/body/auth, response viewer, 20-request history) plus Diagnostic Log and the file tools (search, largest files, backups). Honest limits: no agent mode (needs the browser session from slice 3), no voice, no video attachments with frames, no Markdown rendering in chat bubbles, and the download tools (Music, Video Grabber, Terabox, YouTube, MEGA, Torrent), Passwords, File Sharing, AdBlock, and Settings are not ported yet — they need DownloadStore and the browser session.

- Native Mac release status finalised in the docs (Bodhi 2026-12-07, native slice 5): the README release history now lists v1.2.0 — all four files, including both per-arch native DMGs, are published to the versioned and `latest` releases — the native DMG sizes in README/BUILDING.md are corrected to the published files (arm64 333 MB, Intel 385 MB), and FEATURES.md now lists the native slices 2–4 work (browser tabs, native Downloads table, My Files / AI / Tools) as shipped in this release.

- Mac native — Rekam Forensik (Bodhi 2026-12-07): hook forensik iOS di-port ke CEF — rekam fetch/XHR, crypto.subtle + CryptoJS HMAC, DOM, eval, WebRTC, IndexedDB, service worker, perf, dan DRM/EME lewat CefBridge `mjrForensics`; panel rekaman per host (filter, cari, detail, resep token, replay, statistik, diff baseline); aturan intercept/breakpoint; pindai secret/sink/DRM/sidik jari/EME; ekspor JSON + laporan HTML. Honest limits: screenshot otomatis event penting belum di-port (tidak ada API screenshot halaman di CefSwift 0.3.0), dan cookie halaman terbatas pada document.cookie.

## [1.2.15] - 2026-12-08

### Fixed

- YouTube playlist content now flows up from the bottom navbar: the playlist's inner scroll container (which scrolls inside the page while window.scrollY stays 0) is extended to the viewport bottom edge with inner bottom padding — so new items emerge from behind the bottom tab bar instead of popping in above the browser pill. The covered-bar restore (hole fix), pill position, small/large pill states, and PiP pill are unchanged; originals are saved and restored when the panel closes.

## [1.2.14] - 2026-12-08

### Fixed

- Floating chrome entrance on scroll now comes from the bottom tab bar: the floating media/DevTools row, the navbar buttons, and the collapsed host pill all use a bottom-edge move transition (combined with the existing fade/scale), so they rise from the tab bar instead of appearing from above. Pill position, small/large pill states, morph spring, and the PiP pill are unchanged.

## [1.2.13] - 2026-12-08

### Fixed

- Bottom bar left a see-through hole when its lifted spot was covered by an opaque panel (YouTube playlist entry-point/panel): the lift script now restores a bar (opaque background + original position) while its lifted position is covered by an opaque element, and lifts it again once the panel closes. Dialogs/sheets unchanged; the floating-pill look elsewhere is unchanged.

## [1.2.12] - 2026-12-08

### Fixed

- Posisi floating navbar diperbaiki: kini benar-benar turun mendekat tab bar (padding bawah 2pt). Perubahan v1.2.10/11 keliru menaikkan pil karena ZStack berlabuh bawah — padding bawah justru mengangkat.

### Changed

- Liquid Glass sampai ke akar: semua permukaan material (35 situs) + kartu bersama (MJRCard, MJRStatCard, MJRToolCard, MJRFileCard, MJRActivityCard, kartu detail) kini memakai kaca asli iOS 26+ (helper mjrGlassCard/mjrGlassPanel baru; fallback material + sorot + bayangan di iOS lama). Tab bar bawah adalah TabView sistem — di iOS 26 sudah kaca bawaan Apple, tidak ada override yang meredupkannya. Yang sengaja tetap solid: latar layar penuh, isi List, dan chip/pil penanda status (kontras pilihan harus tetap terbaca).

## [1.2.11] - 2026-12-08

### Fixed

- Pil PiP tidak lagi ketimpa tombol lain di mini-player Beranda YouTube: setelah diletakkan, posisi pil diverifikasi dengan hit-test (5 titik, tembus shadow DOM) dan digeser ke bawah — lalu ke kiri bila mentok — sampai bersih, maks 4 geseran. Tetap dua player: tidak ada kontrol yang disembunyikan, hanya posisi pil yang geser. Mekanisme ini umum untuk semua pemutar mode float, bukan tambalan khusus mini-player.

## [1.2.10] - 2026-12-08

### Fixed

- Hapus Data Penjelajahan tidak lagi menggantung di "Menghapus…": penghapusan kini satu panggilan `removeData` + timeout 8 detik (semua tipe — Cache, Cookie, data situs — kena hang yang sama, dibuktikan bisect 2026-12-08; bukan satu tipe saja). Perbaikan yang sama di DevTools (Hapus cookie / Hapus semua data situs).

### Changed

- Floating navbar browser diturunkan 8pt agar tidak mepet konten halaman (geometri lift mengikuti frame terukur, jadi hitungan lift ikut menyesuaikan sendiri). Kaca Liquid Glass asli (iOS 26+) kini dipakai pil alamat, pil kecil, dan tombol bundar — fallback material + garis sorot + bayangan di iOS lama. Transisi pil kecil ke besar kini morph halus ala Safari (matched geometry) dengan spring yang lebih lembut; transisi tombol diperhalus.

## [1.2.9] - 2026-12-08

### Fixed

- Reload yang kadang mati total (Bodhi 2026-12-08): navigasi yang menggantung selamat dari `reload()` apa adanya, sehingga satu-satunya jalan pulang adalah kill app atau tutup tab. `reload()`/`hardReload()` kini memanggil `stopLoading()` dulu supaya retry mulai dari keadaan bersih di tab yang sama; cabang URL-juga-diulang kini mencoba bentuk percent-encoded kalau `URL(string:)` menolak string URL tab. `webViewWebContentProcessDidTerminate` kini memuat ulang URL tab yang sedang tampil saat proses web-nya diambil alih sistem (jetsam), jadi halaman yang mendadak kosong kembali sendiri tanpa kill app/tutup tab. Tidak ada jalur keputusan navigasi yang ditemukan menelan reload biasa (blokir host iklan, HTTPS-Only, no-redirect, dan tangkap unduhan tidak menyentuh reload normal).

### Added

- Salin Link di menu tekan-lama kartu tab (Tab Overview): selain Buka tab/grup/Tutup tab, kini ada "Salin Link" untuk URL tab itu (disembunyikan kalau tab belum punya URL). Pola yang sama dengan menu tekan-lama pil alamat.

## [1.2.8] - 2026-12-08

### Fixed

- Tabbar web saat rubber-band atas (Bodhi 2026-12-08): kompensasi visualViewport v1.2.7 di-clamp ke shift positif, sehingga saat overscroll atas (scrollY < 0, vv.offsetTop negatif) bar melorot sampai 48px (bot 718 → 766) lalu snap balik. `vvBottomOffset` kini mengembalikan shift bertanda tanpa clamp (guard isFinite) dan ambang di `buildLiftedTransform` memakai |shift|, jadi bar ditahan di 718 di kedua arah rubber-band — hitungan log 23.605s (shift −42, bot 760 = 718 + 42) klop persis. Sinkronisasi visualViewport kini juga dipanggil langsung di listener scroll/resize sebelum schedule(), dengan fallback rAF tetap dipertahankan, supaya tidak ketinggalan satu frame dari handler scroll. Efek keyboard (vv.height mengecil) belum teruji di perangkat — perlu dites apakah bar ikut naik ke atas keyboard atau gesernya kebesaran.

## [1.2.7] - 2026-12-08

### Fixed

- Tabbar web keangkat saat scroll / rubber-band (Bodhi 2026-12-08): log [TABBAR-DBG] membuktikan bar `position: fixed` ikut terseret naik mengikuti pergeseran `visualViewport.offsetTop` (83 → 243, rect naik 160px) padahal `bottom: 75px` tidak berubah, dan lift script menulis ulang style yang sama tiap ~350ms lewat throttle `schedule()` + MutationObserver yang mengawasi atribut `style`. Perbaikan di `bottomBarLiftScript`: kompensasi `visualViewport` (`(offsetTop + height) - innerHeight`, dibagi zoom) ditambahkan ke transform SETELAH pengukuran dead/moved selesai, tanpa `!important`, plus sinkronisasi rAF di event scroll/resize visualViewport; penulisan style dijaga equality (termasuk bentuk ternormalisasi `rgba(127, 127, 127, 0.22)` dan string transform tersimpan `data-mjr-applied-transform`); jalur glass `clearBarBackground` kini ditandai agar tidak memindai ulang tiap pass; `mo.takeRecords()` di akhir `apply()` membuang mutasi internal supaya observer tidak memicu loop sendiri (tick 1 detik tetap jadi batas kebasian). Sheet/dialog sengaja tidak dikompensasi; perilaku release 2-vote dan scroll-hold tidak berubah. Termasuk perbaikan v1.2.6 (seed-v15).

## [1.2.6] - 2026-12-08

### Fixed

- Auto Normal v6 now reaches upgraded installs (Bodhi 2026-12-08): the v1.2.3 bundle upgraded the built-in script from v5 to v6, but saved settings keep the old v5 source — the v1.2.1 seed only appends a missing copy and never refreshes it, so the capacitor 0-8 chooser never appeared on phones updated in place (fresh installs were fine). A seed-v15 migration now pushes the current v6 bundle to the pristine saved copy on first launch, keeping the user's on/off toggle; a deleted or edited copy stays untouched. Includes the v1.2.5 sticky-header fallback.

## [1.2.5] - 2026-12-08

### Fixed

- Sticky headers, lanjutan (Bodhi 2026-12-08): perbaikan v1.2.4 tidak aktif di perangkat — log [STICKY] v1.3 menunjukkan `pillTop=0` (native tidak pernah menanam posisi pil) dan `bodyPadComputed=0px`, sehingga padding bawah body selalu 0 dan header tetap lepas di batas lama. `applyBodyPad` kini memakai fallback rumus `liftEff` (`chromeBottom + 38`) kalau pill top tidak valid, dengan margin 24px yang sama di atas pil. Baris BODY-PAD harus menunjukkan padding sekitar 158px dan header tetap nempel melewati scrollY 211.

## [1.2.4] - 2026-12-08

### Fixed

- Sticky headers no longer freeze mid-page (Bodhi 2026-12-08): a bottom `contentInset` on the scroll view let pages scroll past the content-based scroll limit, but WebKit ends the sticky range at that limit — the inspection site's sticky header stuck only to scrollY 211 (contentHeight − viewportHeight) and then froze, while Safari (no manual inset) was fine. The chrome clearance now lives in the page as `body` padding-bottom, set by the bottom-bar lift script on every site (same margin the lifted bars get, gated on the planted pill top, original padding saved and restored), and the scroll view's bottom contentInset is the safe area only. Scroll-indicator insets are unchanged. Diagnosed with the temporary [STICKY] userscript: header, ancestors, and zoom were all clean; only the scroll geometry limited the range.

## [1.2.3] - 2026-12-07

### Added

- Auto Normal Inspeksi v6 (Bodhi 2026-12-07): capacitor-cabinet chooser - the number of active capacitor filters is now a 0-8 inline chooser on the Capacitor Cabinet card (power-factor field untouched, visual-condition item untouched), alongside the existing 24/25 room-temperature chooser. Same v6 script on iOS/Catalyst (builtin) and Mac native (Userscripts sheet toggle).
- Workflow display names no longer carry a version (Bodhi 2026-12-07): "MJR Browser iOS IPA", "MJR Browser macOS DMG", "MJR Browser macOS Native DMG" - the old "v1.2.0 - Full rename" suffix went stale because GitHub workflow names are static strings; the version stays visible in commit messages and release tags.

## [1.2.2] - 2026-12-07

### Added

- Mac native - Auto Normal Inspeksi bawaan (Bodhi 2026-12-07): the same E&I inspection automation (Auto Normal v5) as iOS, built into the native Mac app and on by default, host-scoped to 10.128.4.218 via CefUserScript matching, with an on/off toggle in the Userscripts sheet. Same behaviour as iOS: auto-selects Normal, auto-fills routine numbers, inline 24/25 chooser for room temperature.
- Catalyst - Auto Normal Inspeksi already included since v1.2.1: the Catalyst target shares the same Sources glob as iOS, so the v1.2.1 builtin is in the Catalyst build with no extra code (verified from project.yml; on-device test still owed).

## [1.2.1] - 2026-12-07

### Added

- Auto Normal Inspeksi builtin (Bodhi 2026-12-07): the E&I inspection automation (Auto Normal v5 userscript) is now built into the app and on by default - no import needed. On the inspection LAN page (10.128.4.218) it auto-selects the Normal option, auto-fills the routine numbers (broken lamps 0, incoming frequency 50, cable terminal temperature 27), and shows an inline 24/25 chooser for the room temperature. Existing installs gain it automatically via builtin seed v14 (a copy deleted by the user stays deleted); it is on/off-only in the Extensions sheet like the other builtins.

## [1.2.0] - 2026-12-06

### Added

- Mac native (Chromium) — Chrome features, all three at once (Bodhi 2026-12-06): page translate (toolbar button + language menu, 20 languages, source auto-detected, "show original" restores the page without reloading; uses the Google Translate web endpoint, no API key — unofficial, swappable later), Chrome Web Store extensions (paste a store URL or 32-letter ID, Chromium downloads + installs it in the background and keeps it updated, active from the next launch; Load Unpacked works immediately; manage page lists installed extensions with enable/disable/reload/uninstall), and Widevine DRM (CDM downloaded from Google by Chromium's component updater; status + "install now" in the app). Widevine is software-only (L3) on an unverified host — services that require Verified Media Path may refuse or cap quality (e.g. max. 720p); the real test is on the Mac. Chrome Sync / Google sign-in stay unavailable (Google closed Sync to third-party Chromium browsers in 2021).

- Mac native (Chromium) — Chrome native messaging host (Bodhi 2026-12-07): the upstream Mister Download Manager extension (Chrome Web Store, id ejoleppdfgjdndddcjoehopknmlglojp) can hand downloads to this app. A new helper binary mjr-native-host (bundled in the app, registered on launch in the Chromium/Chrome/Brave NativeMessagingHosts folders) speaks the extension's protocol and forwards downloads to the app over a Unix socket; the app downloads them into ~/Downloads (single-connection intake with Range resume, browser cookies, POST support) and answers the popup's recent list + pause/resume/remove. v1 limits, honestly: explicit hand-over only (right-click / popup media list) — auto-capture rules, the video button/panel, and video lookup are refused for now; the intake is a minimal downloader, the full multi-connection DownloadEngine port is slice 2. CEF native messaging itself is unproven until tested on a real Mac — the manifest is registered in all three browser folders to cover where CEF looks.

- Mac native (Chromium) — native messaging host v3: YouTube resolver + merge (Bodhi 2026-12-07): the video button now resolves YouTube pages — the app reuses the iOS app's own YouTubeExtraction (YouTubeKit, VISIONOS client, token-exempt URLs) plus the same GrabbedMedia/MediaDetector type tables, so no new protocol was invented. Only H.264 rows are offered (VP9/AV1 cannot be opened by AVFoundation), each video row paired with the best audio; progressive (single-file) rows and an audio-only row are offered too. Picking a video row downloads video + audio in parallel (segmented engine) and merges them into one .mp4 with NativeMediaMuxer (AVFoundation passthrough, fallback re-encode to H.264); if the merge fails entirely, both files are kept separately (same fallback as the iOS app). Honest limits: "made for kids" videos fall back to the stock IOS request (VISIONOS refuses them); bot-gated videos may fail; resume of a YouTube job re-downloads both parts from scratch.

- Mac native (Chromium) — native messaging host v2: "semuanya sekaligus" (Bodhi 2026-12-07): (1) Auto-capture — the host answers {rules: true} from the app's stored rules (upstream DEFAULT_TYPES, 291 extensions; capture on; excluded sites honoured and editable via showSite/hideSite/excludeSite/includeSite). (2) Video button + lookup — the button shows (panel ok, compact); the app resolves direct media files (probe for size) and unencrypted HLS (.m3u8 master -> variant choices by height/bandwidth, media -> TS segments merged to one .ts); YouTube/blob/DASH/encrypted (EXT-X-KEY) or fMP4 (EXT-X-MAP) playlists answer failed/no-choices (full page extraction is not in the native app yet). videoPoll/videoPick use the app-owned token; picking a choice starts the download. (3) Multi-connection engine — the intake now probes (1-byte Range, like the iOS engine) and downloads in 8 parallel Range segments with resume + merge (single stream fallback when the server has no Range support); HLS jobs download segments in parallel. Honest limits remain: no full page extraction, no DASH, no encrypted HLS.

- Mac native (Chromium) — Chrome DevTools (Bodhi 2026-12-07): DevTools Chromium asli (Elements, Console, Network, Sources, Application, dan panel lainnya), dibuka lewat tombol toolbar, pintasan Cmd+Option+I, atau klik-kanan → Periksa elemen. Terbuka di jendela sendiri — CEF tidak bisa menempelkan (dock) DevTools di dalam jendela browser seperti Chrome. Native Mac saja; iOS/Catalyst tetap memakai DevTools buatannya sendiri (WebKit).

### Changed

- Full rename to MJR Browser (Bodhi 2026-12-06): the app is now MJR Browser everywhere — display name, bundle id `com.bangmujer.mjrbrowser` (`.native` for the native Mac app, `.liveactivity`, `.tests`), URL scheme `mjr://` (was `mdm://`), and release files (`mjrbrowser-unsigned.ipa`, `MJRBrowser.dmg`, `MJRBrowser-Native-arm64.dmg`, `MJRBrowser-Native-intel.dmg`). The install script is now `install-mjr-browser.sh`. The old app must be deleted — it is a new app, and iOS/macOS will not migrate its data on their own; install fresh, no data carries over.
- The upstream project this app's ideas come from is still called Mister Download Manager (anefzaoui/misterdownloadmanager) — only this app's own name changed. Internal Swift type names (now MJRSecrets, MJRApp, …) and the data files (`mjr-*.json`) were renamed with the app; they are not user-visible. Old data does not carry over — install v1.2.0 fresh.

### Removed

- Backup & Restore (built in v1.1.22, never released): removed before release (Bodhi 2026-12-07). The old app is not migrated — install v1.2.0 fresh, like a new app; no backup file is made or restored. The Settings → Backup & Restore screen, the passphrase-encrypted .tgz export/import, and the passphrase-sealed vault for passwords, debrid keys, and API secrets are all gone.

### Fixed

- Fixed the v1.2.0 CI failures (IPA run #564, Mac run #158, Native run #38): `NativeExtensions.swift` referenced `CefExtension` / `CefProfile.extensions`, which live in the `CefChromium` module — the native target now depends on that product and imports it, and the Load Unpacked file panel runs on the MainActor.
- Fixed the v1.2.0 CI failures (IPA run #577, Mac run #171, Native run #51): `Sources/NativeHost/main.swift` (top-level code for the `mjr-native-host` tool) no longer compiles into the app targets, so `@main` in `MDMApp` works again; the native messaging host no longer uses Catalyst-unavailable APIs (`Process.executableURL`/`run()` → `NSWorkspace` on Catalyst, `homeDirectoryForCurrentUser` → `getpwuid`); and the host v3 native code now satisfies Swift 6 strict concurrency (`@unchecked Sendable` singletons, `NSLock.withLock` in async contexts, no async closure in `Optional.map`).
- Fixed the v1.2.0 CI failures at head `0d88485` (IPA run #577, Mac run #171, Native run #51): (1) `Sources/NativeHost/` leaked into the iOS/Catalyst targets — `main.swift` (top-level code) clashed with `@main MDMApp` and `NativeHostCore` uses `Process`, which does not exist on iOS/Catalyst — the folder is now excluded from MJRBrowser/MJRBrowserMac (same as `Native/**`); (2) Swift 6 strict concurrency in the native target — `NativeDownloadIntake` and `NativeRulesStore` are now `@unchecked Sendable` (their state is already `NSLock`-guarded), `NSLock` calls in async code use scoped `withLock`, the shared registries in `NativeHostServer`/`NativeVideoLookup` are marked `nonisolated(unsafe)` (access stays lock-guarded), and the YouTube audio probe uses an explicit `if let` (the async `Optional.map` overload is rejected by Swift 6.2).
- Native Mac DMGs are now published to the release: v1.2.0 originally shipped with the IPA and Catalyst DMG only, while the per-arch native DMGs (`MJRBrowser-Native-arm64.dmg`, `MJRBrowser-Native-intel.dmg`) stayed as Actions artifacts. The native workflow now publishes them to the versioned and `latest` releases, and the release body lists all four files.
# Changelog

All notable changes to MJR Browser are documented here, grouped by version. The release notes published on GitHub are generated from the section for each version, plus the Downloads, Compatibility, and Installation sections added by the release workflow (see [BUILDING.md](BUILDING.md)).

## [1.1.22] - 2026-12-06

### Added

- Backup & Restore (Settings → Backup & Restore): one .tgz file carries the whole app — download history + settings, browser settings, history, reading list, tabs, AI chats, API Tester requests, login metadata, and the Downloads folder (optional, size shown). The WHOLE file is encrypted with a passphrase the user chooses (chunked AES-GCM over the gzipped tar, PBKDF2-HMAC-SHA256, 100k rounds) — without the passphrase the backup is opaque, and restore always asks for it. Passwords, debrid keys, the LAN pairing token, and API Tester secrets travel in a second, passphrase-sealed vault inside the backup; the Keychain itself cannot move between bundle ids, so the vault is the bridge, and the passphrase is never stored anywhere. Restore validates the manifest and the gzip CRC and reloads every store live — no restart. Built so the old app can be deleted after the full rename to MJR Browser (v1.2.0) without losing data. Format is tar.gz (chosen by Bodhi); segments of unfinished downloads are not included, and in-flight downloads restore as paused. Removed in 1.2.0 before it ever shipped (Bodhi 2026-12-07) — install fresh instead; see the Removed entry in [1.2.0].

## [1.1.21] - 2026-12-06

### Added

- macOS Native app (slice 1): new `MDMNative` target in this repo — a real macOS app (AppKit + Chromium via CEF/CefSwift 0.3.0, Chromium 158), built alongside the Catalyst app, which is untouched. Slice 1 is the shell: a native window with an address bar (back/forward/reload + URL entry) and a Chromium page view. No downloads yet — those come in slice 2, reusing the Foundation-only download engine. Built by a new `build-native-mac.yml` workflow (per-arch DMG artifacts `MisterDownloadManager-Native-arm64.dmg` / `MisterDownloadManager-Native-intel.dmg`, ~450 MB each, macOS 14+). Pre-release: no downloadable release build yet.

### Fixed

- Fixed the v1.1.21 build break (IPA run #529 + Mac run #123): the iOS/Catalyst targets compile the whole `Sources/` directory, so they also picked up the new native files under `Sources/Native/` — which import `CefSwiftUI`, a macOS-only module the iOS/Catalyst targets do not link ("Unable to find module dependency: 'CefSwiftUI'"). `Sources/Native/` is now excluded from the MDM and MDMMac targets; only the MDMNative target compiles it.
- Fixed the native build break (Native run #3): the CefSwift embed phase could not find `xcode-embed.sh` — the xcconfig path `$(BUILD_DIR)/../../SourcePackages/checkouts/CefSwift` is only correct for plain `xcodebuild build`; under `archive`, BUILD_DIR points into ArchiveIntermediates, so the path landed in the wrong place. The native workflow now uses `xcodebuild build` (with `-derivedDataPath`) instead of `archive`.
- Fixed the native build break (Native run #6): the universal build failed linking CefSwift's `cefswift-helper` — `swift build --arch arm64 --arch x86_64` feeds the ld-only flags `-needed_library`/`-needed_framework` to the clang driver, which rejects them ("unknown argument"). Upstream's Xcode example only builds single-arch and its CI never covers a universal helper build, so the native workflow now builds one architecture per job (arm64 on macOS, x86_64 on Intel).
- Native DMG split per architecture (Bodhi 2026-12-06): one DMG per arch (~450 MB each) instead of one 872 MB Universal DMG — download only your architecture — and DMG compression switched from zlib (UDZO) to lzma (ULMO). No `lipo` merge any more.

## [1.1.20] - 2026-12-06

### Added

- Mac browser is now Floating Chrome (K): the web page is full-bleed and the chrome floats over it — a pill toolbar at the top center (sidebar toggle, back/forward, address pill, media, DevTools, share, tabs, new tab, settings, more menu) and the sidebar as a slide-in overlay summoned by the pill toggle or Cmd+Shift+B. Nothing persistent eats website space. The old Safari-style layout (persistent sidebar + top toolbar) is gone on Mac.
- New Mac design tokens (`Sources/Mac/MacDesign.swift`): sidebar width, floating pill width, restrained corner radii (10/12), compact spacing — iOS DesignSystem untouched.
- Menu bar additions on Mac: File → Buka Downloads (Cmd+J), app menu → Settings (Cmd+,), Lihat → Tampilkan/Sembunyikan Sidebar (Cmd+Shift+B). Trackpad edge-swipe back/forward was already there (browser setting) and stays.
- Unified Mac app shell: the Browser tab is the full-window Floating Chrome browser; other tabs use a resizable, collapsible app sidebar with navigation + Terbaru (last 5 history) + Favorit (last 5 reading list) — tapping an entry opens it in the browser.
- Downloads is now a professional table on Mac: compact rows (icon, name, host/size, progress %, speed/ETA, progress bar), status filter (Semua/Aktif/Antre/Jeda/Selesai/Gagal), search, sorting, selection + detail pane, context menu (pause/resume/retry/open file/show in Finder/delete), pause-all/resume-all.
- My Files is Finder-style on Mac: locations sidebar (Downloads/Documents/Library/Caches/tmp) over the same file browser (text/plist/hex/SQLite editors, ZIP, backups, search, Quick Look).
- Tools is a category workspace on Mac (Semua/Unduhan/Developer/Privasi/Jaringan) with the same real tools — API Tester, DevTools, passwords, diagnostic log, grabber, torrent, Terabox, YouTube, MEGA, AdBlock, file sharing, proxy/DNS, debrid, remote control. No placeholders.
- Shortcuts: Cmd+Shift+T reopens the last closed tab (last 10 kept, incognito and start-page tabs excluded), Cmd+Option+I opens DevTools. Cmd+W close tab was already there. Browser sidebar tabs have a context menu (Duplicate/Close).

### Fixed

- On Mac the sidebar no longer takes 264pt of website width by default; it only appears when summoned.
- Fixed a Mac build break in v1.1.20: `macPageLayer` (the shared Mac page layer: web view, start page, load-error scrim) was accidentally deleted with the old Safari-style layout while the new Floating Chrome view still used it (`cannot find 'macPageLayer' in scope`). Restored verbatim from v1.1.19.

## [1.1.19] - 2026-12-06

### Added

- Mac browser redesigned from Bodhi's mock (dark Safari + Chrome blend): refined sidebar with vibrancy and sleeker icons (Start Page, Tab Groups, tabs, Saved/Bookmark/Reading List/History), a unified address + tab bar across the top with a tab-count button, and the app title with Unduhan / AI / My Files / Tools at the bottom of the sidebar — Unduhan switches to the Downloads tab, the other three open as panel overlays instead of switching the whole window away from the browser.
- Browser is now the default tab on Mac: the app opens on the browser instead of Downloads.
- Start Page on Mac is cleaner and denser: smaller translucent favourite cards, compact "Terakhir Dikunjungi" and "Rekomendasi" rows, and the privacy report moved to a small shield icon in the search field (the big privacy card is iPhone-only now).
- Downloads on Mac redesigned in the same language: download rows are translucent glass cards, and the empty detail column is a centred glass card.

### Fixed

- HTTP errors on Mac (e.g. 429 Too many requests) are now a clean system-standard alert sheet (Reload / Dismiss) instead of the custom card pinned to the page. iPhone keeps the card.
- Compile errors in the Start Page sections (Mac/iPhone if/else branches returning different view types) — wrapped in Group.

## [1.1.18] - 2026-12-05

### Added

- The Mac browser now looks and works like Safari on macOS: sidebar (Start Page, tab groups, open tabs, bookmarks, reading list, history), top toolbar (back/forward, address field, share, new tab), and the page filling the window. The iPhone floating bottom pill is gone on Mac.
- Automatic macOS install script (`install-mdm-mac.sh` at the repo root): downloads the latest DMG, installs the app to Applications, clears the quarantine attribute, and opens the app — one command instead of the manual steps.

### Fixed

- The browser ⋯ menu can no longer get stuck open on Mac: on Catalyst it was a centered sheet with no swipe-to-dismiss. Its actions now live in toolbar buttons and a native Mac menu that closes on outside click.
- Build failure in the first v1.1.18 push: the Swift compiler could not type-check the browser `body` once the Mac branch was added next to the iPhone layout ("try breaking up the expression into distinct sub-expressions"). The iPhone layout is now its own view, so the build compiles again.
- Second build failure, same type-check error at `var body`: splitting out the iPhone layout was not enough — the GeometryReader now branches between two different opaque view types, and the `.onAppear` closure was ~60 lines. Both branches are now type-erased with `AnyView`, and the session wiring moved into `configureSession(geo:)`, so the body is back to the shape that compiled in v1.1.17.
- Third build failure, same type-check error at `var body`: the AnyView wrap did not help either — the body was still one ~220-line chained expression with the Mac/iPhone branch inside it. The body is now split into three small pieces (`browserContent` for the branch, `browserBase` for chrome + lifecycle modifiers, `browserSheets` for the sheet presentations), and `body` itself is four lines.

## [1.1.17] - 2026-12-05

### Fixed

- The macOS DMG now launches on Intel Macs: the merge step (`lipo -create`) wrote the Universal binary without the executable bit, so Finder refused to open it ("The application can't be opened", `permission denied` from Terminal). The build now restores the executable bit after merging. The install note now covers macOS Tahoe, where unsigned apps need `xattr -cr` once before the first launch.

## [1.1.16] - 2026-12-05

### Fixed

- Terabox videos now play inline without logging in: when the file-info API refuses anonymous access (error 2, verification required), the player reads the file list, share ID, and owner key from the page's own state and builds the stream URL directly (verified against a live share: the stream playlist is returned).

## [1.1.15] - 2026-12-05

### Fixed

- Empty ad slots that hold only an iframe (such as Google ad units) are now folded away, and containers whose text is not actually rendered are treated as empty, so footers move up on pages such as MediaFire download pages.
- Wrappers whose minimum height forces a large empty gap below the last visible content now have that minimum height trimmed; vertically centered layouts are left alone.

## [1.1.14] - 2026-12-05

### Added

- The browser now collapses large empty gaps on every site: a tall container with no visible text, media, controls, or links (usually a failed ad slot) is folded away after two consecutive checks, so the content below it — such as a page footer — moves up to fill the space. Late-loading content is protected by the two-check delay, and app roots, video containers, and content-bearing elements are never folded.

## [1.1.13] - 2026-12-05

### Fixed

- Terabox share list no longer goes blank after entering selection mode ("Pilih Semua"): the ad cleanup can no longer hide a list container (or any container holding interactive content such as checkboxes, or with many descendants) while React is re-rendering it.

## [1.1.12] - 2026-12-05

### Added

- Terabox share button: Terabox share pages now show a floating "Unduh di MDM" button that sends the share link straight to the Terabox downloader, prefilled and ready to download.
- GitHub run-summary dialog now uses the iOS 26 Liquid Glass look (frosted translucent background with blur) in the browser.

### Fixed

- Terabox video pages no longer render blank: the ad cleanup can no longer hide the video view container (including the app root's direct child) while React is still rendering, and the "Unduh TeraBox" download bar is now removed on both mobile and desktop.
- GitHub run-summary dialog is now taller (92% of viewport height) so more of the summary is visible at once; it stays docked at the bottom and is never lifted.

## [1.1.11] - 2026-12-05

### Fixed

- GitHub run-summary bottom sheets are no longer lifted into the middle of the page by the bottom-bar lift script. Docked dialog sheets (tag or role `dialog`, bottom-anchored, 80–90% of viewport height) are now excluded from lifting, and their scrollable content gets bottom padding instead so the lowest items stay reachable above the browser chrome.

## [1.1.10] - 2026-12-05

### Fixed

- MediaFire: empty bottom bars (unfilled ad slots with no visible content) are no longer lifted, so no floating white box appears under the media and DevTools buttons.
- Terabox web pages no longer render blank: the ad cleanup can no longer hide the SPA root container (`#app`) while React is still rendering.
- Reddit web feeds no longer disappear: the feed ad hider refuses containers that hold real posts.

### Added

- Address bar pill (Via-style): tapping the host pill opens the address field with the full URL selected, ready to type or paste.
- General guard across all hide scripts: no ad-hiding path may hide the app root container or a container holding original content. Verified in the lab (6/6).

## [1.1.9] - 2026-12-05

### Added

- iPad: dedicated layout — sectioned sidebar (Browser / Downloads with active-count badge / Files / Tools) and two-column Downloads (list + detail side by side).
- macOS (Mac Catalyst): new `MDMMac` target with a native Mac shell — sectioned sidebar, toolbar, and menu bar (File → New Download ⌘N, View → switch tabs ⌘1–⌘5). Live Activity is disabled on Mac.
- macOS Universal DMG (Apple Silicon + Intel) published by the `build-mac` workflow.

### Changed

- Includes the v1.1.8 floating-button behaviour (no separate 1.1.8 IPA).

## [1.1.8] - 2026-12-05

### Changed

- Scrolling down now hides the floating DevTools (`</>`) and media buttons together with the collapsing bottom bar, leaving a clean page view. Scrolling up (or tapping the pill) brings them back with the same spring animation.

## [1.1.7] - 2026-12-05

### Changed

- Code restructured into one folder per service (`App/`, `Browser/`, `Userscripts/`, `Extensions/`, `YouTube/`, `Downloads/`, `Media/`, `Tools/`, `Mac/`). Files were moved byte-identical; no feature was changed, added, or removed.

## [1.1.6] - 2026-12-05

### Added

- Safari-style collapsing bottom chrome: scrolling down shrinks the bottom bar to a small host pill; scrolling up (or reaching the top) restores the full bar.

## [1.1.5] - 2026-12-05

### Fixed

- GitHub drawer can now be scrolled to the bottom: the drawer's scroll area gets bottom padding equal to the browser chrome height + 24 pt, so the last repository rises above the chrome.

## [1.1.4] - 2026-12-05

### Fixed

- The lift script no longer lifts content inside a full-height top-anchored drawer panel (walk-up of up to 6 levels), so the GitHub drawer header and feed stay in place.

## [1.1.3] - 2026-12-05

### Fixed

- Root cause of the sidebar jumping: the bottom-bar lift script lifted GitHub's drawer. Full-height top-anchored panels are now excluded from "occluded dialog" lifting.

## [1.1.2] - 2026-12-05

### Fixed

- Sidebar/drawer jumping fixed at the root: the lift script no longer treats the GitHub drawer as a liftable dialog.
- Ad-cleanup substring selectors no longer run on every site (they hid GitHub's header and Vidio's navigation); the Terabox-only selectors are scoped to Terabox.

## [1.1.1] - 2026-12-05

### Fixed

- YouTube downloader: Video and Music tabs, one Download button per row, and a progress bar (video 0–50%, audio 50–100%, then merging).
- MEGA downloads now use 1 MB chunks with per-chunk progress (previously a single 8 MB chunk showed 0% until the file arrived).

## [1.1.0] - 2026-12-05

### Added

- YouTube and MEGA downloader cards in Tools (paste a link, pick a quality, download — no page needs to be open).
- DRM logging in forensics: key systems, initData/pssh (system ID + KIDs), license requests and key status, HLS `#EXT-X-KEY` and DASH ContentProtection detection, ClearKey key recording, a DRM timeline, and license replay scripts. Content keys never leave the CDM by design.

## [1.0.99] - 2026-12-04

### Added

- Six power-browser tools in the ⋯ menu: Capture All, Export Session, Download Playing Video (HLS segments remuxed to one `.mp4`), full-page PDF screenshot, Download All Images (one ZIP), View Source.
- Forensics: mp4 recording, redirect and cookie chains, Service Worker and Cache snapshots, GraphQL detection, WASM exports/imports, waterfall timing, Postman and OpenAPI export, full fingerprint profile, DOM diff, WebRTC inspection, IndexedDB dump, JS source maps, security-sink scanner, token replay, third-party tracker map, userscript generation, and curl/PHP/Python replay-script generation.

## [1.0.98] - 2026-12-04

### Added

- Advanced reverse-engineering tier: intercept and modify live requests (block, replace URL, set header, replace body, substitute response for fetch), request breakpoints (hold, edit, release or cancel; auto-release after 60 s), a secret scanner for downloaded JS, eval and WebAssembly detection, one-tap auto-decode (JWT/base64/hex/URL-encoded), and a call graph.

## [1.0.97] - 2026-12-04

### Added

- Per-website forensics: recordings separated by host, DOM and script trace, cookie flow (Set-Cookie vs. Cookie sent), request replay, fingerprinting detection, sendBeacon and EventSource logging, full-text search, baseline diff, HTML report export, and an in-app guide.

## [1.0.96] - 2026-12-04

### Added

- Forensics toolkit completed: Copy as cURL, Export HAR, JS beautifier, API endpoint extractor (one tap to the API Tester), WebSocket frame logger, storage exporter, and saving any network response body to Downloads.

## [1.0.95] - 2026-12-04

### Added

- Forensic recording in the ⋯ menu: logs every fetch/XHR (with the calling JS file and function), WebCrypto/CryptoJS HMAC operations, key imports and hashes; decodes JWTs, links `sign` parameters to the HMAC that produced them, parses `.m3u8` playlists, and diffs cookies, localStorage, and sessionStorage. Exports as a JSON report.

## [1.0.94] - 2026-12-04

### Added

- Download Web Source in the ⋯ menu: saves the current page as a working offline copy (live DOM as `index.html` plus scripts, stylesheets, images, and fonts, with references rewritten to relative local paths) into a folder and a ZIP in Downloads. Limits: one page, at most 200 files / 100 MB total / 20 MB per file; video and audio are skipped.

## [1.0.93] - 2026-12-04

### Added

- Automatic stream detection on any site: when a page shows a dead video preview but already exposes a playable stream URL (`og:video`, `twitter:player:stream`, or an `.m3u8`/`.mp4` URL in an inline script), a native video player is injected over the preview with fallback to the next URL.

## [1.0.92] - 2026-12-04

### Added

- Ad and popup cleanup now runs on every site the Browser tab opens (ad slots, sponsored boxes, Taboola/Outbrain widgets, ad iframes, "Open in App" nags, recommendation sections, app/Premium modals). The Terabox inline video player stays Terabox-only.

## [1.0.91] - 2026-12-04

### Added

- Terabox page cleanup: ads, recommendation sections, and the upload tooltip hidden by class; promo cards and app/Premium/upload modals hidden by text. The file list, player, and Download / Save to TeraBox buttons stay.

## [1.0.90] - 2026-12-04

### Fixed

- Terabox inline playback no longer hangs the page on load: full-DOM scans are debounced, app nags are hidden instead of removed, scans wait until the page finishes loading, and failed share lookups are capped.

## [1.0.89] - 2026-12-03

### Added

- Terabox share pages play inline in the web view: the page script builds the HLS URL and injects a native video player over the preview.

## [1.0.88] - 2026-12-03

### Added

- Terabox in-app playback: share links resolve in-app and stream the HLS playlist (1080 → 720 → 480 → 360).

## [1.0.87] - 2026-12-03

### Added

- Music and video player in Tools: Spotify-style library scanned from Downloads, mini player bar, full now-playing sheet with queue, shuffle, and repeat; video opens in the native player. Background audio via the audio background mode.

## [1.0.85] - 2026-12-03

### Added

- Music entry in Tools: lists downloaded songs and videos with embedded artwork (audio) or first frame (video); a big play button plays all songs from the top.

## [1.0.84] - 2026-12-03

### Fixed

- Downloads are saved with their real extensions (`.mp4`/`.m4a`, from the response MIME type) instead of `.tmp`, so AVFoundation can open them and download-time merging works.

## [1.0.76] - [1.0.83] - 2026-12-02–2026-12-03

### Added

- YouTube downloads: player requests use the visionOS client (whose URLs are served without a token), with an iOS-client fallback; video + audio are merged into one `.mp4` automatically (AVFoundation passthrough, no re-encoding); H.264 rows are offered first; rows are de-duplicated by resolution and labelled with their codec; downloaded tracks can be merged from the download detail screen.

## [1.0.75] - 2026-12-02

### Added

- Timer bypass menu (AdBlock & Extensions / Settings): three modes (Virtual Clock 50×, Aggressive Resolver, Both) to speed up countdowns on download pages, with an optional auto-tap of the Get Link button (off by default).

## Earlier releases

Releases before 1.0.75 are listed on the [releases page](https://github.com/bangmujer/mjr-browser-ios-macos/releases) with their versioned tags.
