// TimerBypassMenu.swift
//
// Menu baru "Lewati Timer" untuk MJR Browser — iOS.
// File BARU: taruh di Sources/ (project.yml sudah meng-glob seluruh
// folder Sources, jadi tidak perlu ubah project.yml untuk file ini).
//
// Revisi 2026-12-02 (koreksi Ruslim): TIDAK ada bridge native, TIDAK ada
// log link, TIDAK ada salin clipboard, TIDAK ada panel hasil resolve.
// Alurnya di halaman web langsung: tap "Download Now" -> timer dilewati
// -> tombol "Get Link" yang muncul diketuk SENDIRI oleh Ruslim.
// Auto-klik Get Link default OFF (toggle tetap ada, bisa dihidupkan
// kalau suatu saat dia mau). Menu hanya mengontrol itu: master toggle,
// mode, dan toggle auto-klik.
//
// Isi file ini:
//  1. TimerBypassMode — mode timer bypass (pengganti toggle tunggal).
//  2. TimerBypassMenuView — menu SwiftUI-nya.
//
// Yang MASIH harus diedit di file lama (lihat README-TERAPKAN.md):
//  - BrowserSettings di Browser.swift: tambah `timerBypassMode` dan
//    `autoClickGetLink` (default false). Tidak ada model/log link,
//    tidak ada handler bridge native yang perlu didaftarkan.
//  - AdBlockPanelView + Settings (SecondaryViews): NavigationLink ke menu ini.
//  - project.yml: MARKETING_VERSION 1.0.69 -> 1.0.70.

import SwiftUI

// MARK: - Mode timer bypass

/// Mode timer bypass. Default `.virtualClock` = perilaku v1.0.69 persis,
/// supaya instalasi lama tidak berubah perilakunya saat update.
///
/// - virtualClock: jam virtual 50x + timer /50, hanya saat episode
///   countdown armed (v1.0.65–v1.0.69). Paling aman untuk halaman biasa.
/// - resolver: pemetaan agresif ala userscript "Universal JS:Void &
///   Timer Link Resolver" (interval 400–5000 ms -> 25 ms, timeout
///   800–20000 ms -> 20 ms) + buka tombol terkunci — TAPI hanya saat
///   episode armed, bukan global sejak load. Tanpa jam virtual.
/// - both: jam virtual 50x + pemetaan/unlock resolver. Timer
///   TIDAK di-scale dua kali: pemetaan agresif resolver dimatikan di
///   mode ini, karena /50 + jam virtual sudah menangani countdown
///   berbasis deadline maupun berbasis timer.
///
/// Di SEMUA mode, setelah timer selesai dilewati, tombol "Get Link"
/// diketuk SENDIRI oleh Ruslim (auto-klik default OFF — hanya diklik
/// otomatis kalau toggle "Otomatis klik Get Link" dihidupkan).
enum TimerBypassMode: String, Codable, CaseIterable, Identifiable {
    // Judul diselaraskan dengan kembaran native di
    // NativeUserScripts.TimerBypassMode (audit v1.2.46): kasus/raw
    // value sama; kalau menambah kasus, ubah di kedua tempat.
    case virtualClock
    case resolver
    case both

    var id: String { rawValue }

    var title: String {
        switch self {
        case .virtualClock: return "Jam Virtual 50x"
        case .resolver: return "Resolver Agresif"
        case .both: return "Keduanya"
        }
    }

    var subtitle: String {
        switch self {
        case .virtualClock:
            return "Perilaku v1.0.69. Countdown berbasis timer maupun deadline dipercepat 50x selama episode download, lalu kamu ketuk tombol Get Link sendiri."
        case .resolver:
            return "Pemetaan timer agresif (25 ms / 20 ms) + buka tombol terkunci. Tanpa jam virtual. Setelah timer habis, kamu ketuk tombol Get Link sendiri."
        case .both:
            return "Jam virtual 50x + buka tombol terkunci. Timer hanya di-scale sekali (tidak dobel). Setelah timer habis, kamu ketuk tombol Get Link sendiri."
        }
    }
}

// MARK: - Menu "Lewati Timer"

struct TimerBypassMenuView: View {
    @EnvironmentObject var store: DownloadStore

    private var modeBinding: Binding<TimerBypassMode> {
        Binding(
            get: { store.browserSettings.timerBypassMode },
            set: {
                store.browserSettings.timerBypassMode = $0
                store.saveBrowserSettings()
                // BrowserView sudah me-reload halaman HANYA setelah
                // script baru terdaftar (perbaikan v1.0.67), jadi
                // ganti mode di sini langsung berlaku di reload berikut.
            }
        )
    }

    private var masterBinding: Binding<Bool> {
        Binding(
            get: { store.browserSettings.skipTimers },
            set: {
                store.browserSettings.skipTimers = $0
                store.saveBrowserSettings()
            }
        )
    }

    private var autoGetLinkBinding: Binding<Bool> {
        Binding(
            get: { store.browserSettings.autoClickGetLink },
            set: {
                store.browserSettings.autoClickGetLink = $0
                store.saveBrowserSettings()
            }
        )
    }

    private func modeRow(_ mode: TimerBypassMode) -> some View {
        Button {
            modeBinding.wrappedValue = mode
        } label: {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(mode.title).foregroundStyle(.primary)
                    Text(mode.subtitle)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if store.browserSettings.timerBypassMode == mode {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!store.browserSettings.skipTimers)
    }

    var body: some View {
        Form {
            Section("Lewati Timer") {
                Toggle("Lewati timer", isOn: masterBinding)
                Text("Master switch. Mati = tidak ada timer yang dipercepat dan tidak ada klik otomatis. Nyala = bypass aktif hanya saat episode countdown download (habis tap tombol download, atau saat countdown terkunci terlihat di halaman). Halaman biasa tidak disentuh. Setelah timer dilewati, tombol Get Link kamu ketuk sendiri — auto-klik default mati.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Mode") {
                modeRow(.virtualClock)
                modeRow(.resolver)
                modeRow(.both)
                Text("Kenapa tidak ada mode \"Resolver saja, global\"? Pelajaran v1.0.68: scaling timer di semua halaman sejak load membuat carousel/slider balapan. Di semua mode, scaling timer HANYA aktif selama episode countdown.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Otomatis klik Get Link") {
                Toggle("Otomatis klik Get Link", isOn: autoGetLinkBinding)
                    .disabled(!store.browserSettings.skipTimers)
                Text("Default MATI — kamu mengetuk tombol Get Link sendiri setelah timer dilewati. Kalau toggle ini dihidupkan, barulah script mengklik tombol Get Link itu otomatis, sekali saja, dalam 60 detik setelah timer selesai.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Alurnya di halaman web langsung: tap tombol \"Download Now\" (biasanya javascript:void(0)) -> timer/countdown dilewati script -> begitu tombol \"Get Link\" muncul di halaman itu, kamu ketuk sendiri. Tidak ada panel, tidak ada salin link, tidak ada log.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Kalau tombol Get Link tidak muncul dalam 60 detik setelah timer selesai, script berhenti diam-diam, tidak spam klik.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Tanpa Redirect") {
                Toggle("Tanpa redirect", isOn: Binding(
                    get: { store.browserSettings.noRedirects },
                    set: {
                        store.browserSettings.noRedirects = $0
                        store.saveBrowserSettings()
                    }
                ))
                Text("Klik tombol download langsung ke link finalnya dan membuang popup ke situs lain. Tanpa Redirect memastikan klik Get Link-nya sampai ke link itu (bukan ke popup). Popup login/pembayaran yang sah bisa ikut tertahan — matikan kalau perlu.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Batasan — jujur") {
                Text("Timer yang ditegakkan server dan verifikasi manusia (mis. Cloudflare) tidak bisa dilewati. Kalau countdown ternyata dikunci server, bypass berhenti sendiri (stand-down) supaya halaman berjalan normal.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Auto-klik default mati. Kalau dihidupkan, auto-klik memakai klik halaman biasa (el.click()). Sebagian kecil situs hanya merespons ketukan asli pengguna — kalau tombol Get Link sudah terlihat tapi tidak jalan sendiri, ketuk manual saja, tombolnya sudah dibuka script.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Lewati Timer")
        .navigationBarTitleDisplayMode(.inline)
    }
}
