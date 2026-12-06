import CefSwiftUI
import SwiftUI

// Widevine (DRM) di app Mac native: CefSwift sudah mengaturnya otomatis
// (services.protectedMedia = .automatic di runtimeConfiguration) — Chromium
// mengunduh CDM dari Google lewat component updater. Yang ditampilkan di
// sini: status + tombol pasang sekarang. Catatan jujur: CDM-nya software
// (L3) di host yang tidak terverifikasi — layanan yang minta Verified
// Media Path bisa menolak atau membatasi kualitas (mis. maks. 720p);
// penentu akhirnya tes di Mac.
struct NativeWidevineView: View {
    @State private var stateText = "Memeriksa…"
    @State private var isWorking = false
    @State private var lastError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Widevine (DRM)").font(.title2)
            Text("Status: \(stateText)")
            Button("Pasang Widevine sekarang") {
                Task {
                    isWorking = true
                    lastError = nil
                    do {
                        let state = try await CefRuntime.shared.installWidevine()
                        stateText = Self.describe(state)
                    } catch {
                        lastError = "Gagal memasang Widevine: \(error.localizedDescription)"
                    }
                    isWorking = false
                }
            }
            .disabled(isWorking)
            Text("Widevine membuat video ber-DRM (Spotify, dll.) bisa diputar. CDM yang dipakai software (L3) di host yang tidak terverifikasi — sebagian layanan membatasi kualitas atau menolak; tes di Mac yang menentukan.")
                .font(.caption).foregroundStyle(.secondary)
            if let error = lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding()
        .frame(minWidth: 480, minHeight: 260)
        .onAppear { stateText = Self.describe(CefRuntime.shared.widevine) }
    }

    private static func describe(_ state: CefRuntime.WidevineState) -> String {
        switch state {
        case .unavailable: return "Tidak tersedia (component updater mati)"
        case .notInstalled: return "Belum terpasang"
        case .installing: return "Mengunduh…"
        case .installed(let version): return "Terpasang (v\(version))"
        case .failed: return "Gagal mengunduh — coba lagi"
        }
    }
}
