import AppKit
import SwiftUI

// MARK: - Token desain native (slice 4)
//
// Pengganti token DesignSystem iOS (Color.mjrBackground / mjrSurface /
// mjrBorder / mjrAccent) yang tidak ada di target native. Pakai warna
// sistem AppKit supaya ikut tema terang/gelap macOS tanpa token sendiri.

extension Color {
    /// Latar jendela (pengganti mjrBackground).
    static let nativeBackground = Color(nsColor: .windowBackgroundColor)
    /// Latar kartu/baris (pengganti mjrSurface).
    static let nativeSurface = Color(nsColor: .controlBackgroundColor)
    /// Latar kartu redup — ubin ikon, chip (pengganti mjrSurfaceMuted).
    static let nativeSurfaceMuted = Color(nsColor: .controlColor)
    /// Garis pemisah (pengganti mjrBorder).
    static let nativeBorder = Color(nsColor: .separatorColor)
    /// Aksen sistem (pengganti mjrAccent).
    static let nativeAccent = Color(nsColor: .controlAccentColor)
}

/// Format ukuran file, perilakunya sama dengan formatBytes() di
/// Models.swift (iOS) supaya angka di My Files native konsisten.

// MARK: - Liquid Glass macOS
//
// Salinan native dari helper kaca iOS (MJRGlass.swift) — target native
// tidak mengompilasi file itu, jadi salinannya hidup di sini (audit
// v1.2.46: komentar lama yang mengatribusikannya ke "DesignSystem iOS"
// itu salah; sumbernya MJRGlass.swift — kalau mengubah helper di sana,
// samakan juga di sini).

extension View {
    /// Kaca Liquid Glass untuk kartu/panel bersudut di target native:
    /// salinan mjrGlassCard() dari MJRGlass.swift. glassEffect asli di
    /// macOS 26+, material tipis + garis sorot + bayangan di macOS lama.
    /// Jangan untuk latar layar penuh, isi List yang panjang, atau
    /// chip/pil penanda status.
    @ViewBuilder
    func mjrGlassCard(cornerRadius: CGFloat) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            self
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius).stroke(Color.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
        }
    }

    /// Kaca Liquid Glass untuk panel persegi di target native: salinan
    /// mjrGlassPanel() dari MJRGlass.swift. Pola yang sama dengan
    /// mjrGlassCard, bentuk Rectangle.
    @ViewBuilder
    func mjrGlassPanel() -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: Rectangle())
        } else {
            self
                .background(.ultraThinMaterial)
                .overlay(Rectangle().stroke(Color.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
        }
    }
}
func nativeFormatBytes(_ bytes: Int64) -> String {
    let b = Double(bytes)
    if b < 1024 { return "\(bytes) B" }
    if b < 1024 * 1024 { return String(format: "%.1f KB", b / 1024) }
    if b < 1024 * 1024 * 1024 { return String(format: "%.1f MB", b / (1024 * 1024)) }
    return String(format: "%.2f GB", b / (1024 * 1024 * 1024))
}

/// Empty state gaya WQEmptyState (iOS 16 tidak punya
/// ContentUnavailableView) — dipakai My Files / Tools native.
struct NativeEmptyState: View {
    let title: String
    let systemImage: String
    let subtitle: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage).font(.largeTitle).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

/// Salin teks ke clipboard macOS (pengganti UIPasteboard di iOS).
enum NativePasteboard {
    static func copy(_ string: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(string, forType: .string)
    }
}

/// Ikon + warna baris file berdasarkan ekstensi (pengganti
/// DownloadCategory di DownloadStore — file itu tidak ada di target
/// native, dan My Files tidak butuh kategori download).
enum NativeFileIcon {
    static func forFile(_ url: URL) -> (systemImage: String, color: Color) {
        switch url.pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "bmp", "tiff":
            return ("photo", .blue)
        case "mp4", "mov", "m4v", "mkv", "avi", "webm":
            return ("film", .purple)
        case "mp3", "m4a", "wav", "flac", "aac", "ogg":
            return ("music.note", .pink)
        case "zip", "rar", "7z", "tar", "gz", "xz", "bz2", "ipa":
            return ("archivebox", .orange)
        case "pdf":
            return ("doc.richtext", .red)
        case "txt", "md", "log", "csv":
            return ("doc.text", .gray)
        case "json", "xml", "yaml", "yml", "toml", "ini", "plist":
            return ("doc.text.magnifyingglass", .teal)
        case "swift", "js", "ts", "m", "c", "h", "java", "kt", "go", "rs", "py", "sh", "html", "css", "sql":
            return ("chevron.left.forwardslash.chevron.right", .green)
        case "db", "sqlite", "sqlite3":
            return ("cylinder", .indigo)
        case "dmg", "pkg", "app":
            return ("app.badge", .secondary)
        default:
            return ("doc", .gray)
        }
    }
}
