import SwiftUI

// MARK: - Kaca Liquid Glass bersama (iOS / Catalyst)
//
// mjrGlassCard/mjrGlassPanel dipakai target MJRBrowser + MJRBrowserMac.
// Target Mac NATIVE (MJRBrowserNative) TIDAK mengompilasi file ini —
// sources-nya eksplisit di project.yml dan tidak memasukkan
// MJRGlass.swift; salinan native-nya hidup di
// Sources/Native/NativeDesign.swift (audit v1.2.46: komentar lama yang
// mengklaim file ini dipakai semua target itu salah, dan drift antar
// salinan pernah mematahkan build di v1.2.22 — kalau mengubah helper
// di sini, samakan juga salinan native-nya).
// File ini sengaja SwiftUI murni (tanpa UIKit): DesignSystem.swift tidak bisa
// masuk target native karena `import UIKit` + UIColor di baris atasnya
// (v1.2.12, native run #124: "some View has no member 'mjrGlassCard'").
// Guard ketersediaan menyebut iOS DAN macOS: glassEffect butuh
// iOS 26 / macOS 26; di sistem lama fallback-nya material tipis.

extension View {
    /// Kaca Liquid Glass untuk kartu/panel bersudut: glassEffect asli di
    /// iOS 26+ / macOS 26+, material tipis + garis sorot + bayangan di
    /// sistem lama. Dipakai semua kartu permukaan (MJRCard dkk.) dan
    /// bilah — JANGAN untuk latar layar penuh, isi List yang panjang,
    /// atau chip/pil penanda status (kontras pilihan harus tetap solid).
    @ViewBuilder
    func mjrGlassCard(cornerRadius: CGFloat) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            self
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius).stroke(Color.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
        }
    }

    /// Kaca Liquid Glass untuk panel persegi (sidebar/panel Mac, bilah
    /// pemutar): pola yang sama dengan mjrGlassCard, bentuk Rectangle.
    @ViewBuilder
    func mjrGlassPanel() -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            self.glassEffect(.regular, in: Rectangle())
        } else {
            self
                .background(.ultraThinMaterial)
                .overlay(Rectangle().stroke(Color.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
        }
    }
}
