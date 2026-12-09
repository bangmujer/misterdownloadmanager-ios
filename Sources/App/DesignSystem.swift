import SwiftUI
import UIKit

/// MJR Browser Design System (Phase 3, Paket B).
///
/// The single source of truth for color, type, spacing, corner radii and the
/// reusable components listed in the redesign brief. Colors are adaptive:
/// the dark values are the brief's premium palette (#0B1220 / #131E30 /
/// #237BFA / #23C8D8) and the light values are the same tokens lightened, so
/// one set of components serves both Premium Dark and Premium Light.
///
/// Constraints honored here: iOS 16.0 deployment target (no
/// `.buttonBorderShape`, no `sensoryFeedback`, no `ContentUnavailableView`),
/// no animation that fights scrolling (progress bars update without explicit
/// animation), and haptics through UIKit so they work on iOS 16. Context
/// menus stay native SwiftUI `.contextMenu` — there is deliberately no
/// custom context-menu component.

// MARK: - Color tokens

private extension Color {
    init(mjrHex: UInt32) {
        self.init(
            red: Double((mjrHex >> 16) & 0xFF) / 255,
            green: Double((mjrHex >> 8) & 0xFF) / 255,
            blue: Double(mjrHex & 0xFF) / 255
        )
    }
}

private extension UIColor {
    convenience init(mjrHex: UInt32) {
        self.init(
            red: CGFloat((mjrHex >> 16) & 0xFF) / 255,
            green: CGFloat((mjrHex >> 8) & 0xFF) / 255,
            blue: CGFloat(mjrHex & 0xFF) / 255,
            alpha: 1
        )
    }
}

private func mjrDynamicColor(dark: UInt32, light: UInt32) -> Color {
    Color(UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(mjrHex: dark) : UIColor(mjrHex: light)
    })
}

extension Color {
    /// Primary app background.
    static let mjrBackground = mjrDynamicColor(dark: 0x0B1220, light: 0xF2F5F9)
    /// Card / secondary surface.
    static let mjrSurface = mjrDynamicColor(dark: 0x131E30, light: 0xFFFFFF)
    /// Lower-emphasis surface (progress tracks, icon wells, chips).
    static let mjrSurfaceMuted = mjrDynamicColor(dark: 0x1B2A44, light: 0xE8EEF5)
    /// 1px card borders.
    static let mjrBorder = mjrDynamicColor(dark: 0x24344F, light: 0xD9E2EC)
    /// Primary accent.
    static let mjrAccent = Color(mjrHex: 0x237BFA)
    /// Secondary accent.
    static let mjrAccent2 = Color(mjrHex: 0x23C8D8)
    static let mjrSuccess = Color(mjrHex: 0x26B77A)
    static let mjrWarning = Color(mjrHex: 0xF0A33B)
    static let mjrError = Color(mjrHex: 0xEF5B65)
    /// Secondary text.
    static let mjrMuted = mjrDynamicColor(dark: 0xA4B1C4, light: 0x5B6B80)
}

// MARK: - Type, spacing, radii

extension Font {
    static let mjrDisplay = Font.system(size: 34, weight: .bold)
    static let mjrTitle = Font.system(size: 20, weight: .semibold)
    static let mjrHeadline = Font.system(size: 17, weight: .semibold)
    static let mjrBody = Font.system(size: 17, weight: .regular)
    static let mjrCaption = Font.system(size: 13, weight: .regular)
    static func mjrMono(size: CGFloat) -> Font { .system(size: size, design: .monospaced) }
}

enum MJRRadius {
    static let card: CGFloat = 20
    static let control: CGFloat = 14
    static let pill: CGFloat = 999
}

enum MJRSpacing {
    static let section: CGFloat = 20
    static let card: CGFloat = 16
    static let row: CGFloat = 12
    static let compact: CGFloat = 8
}

// MARK: - Haptics (UIKit, iOS 16-safe)

enum MJRHaptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func select() { UISelectionFeedbackGenerator().selectionChanged() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func error() { UINotificationFeedbackGenerator().notificationOccurred(.error) }
}

// MARK: - Status tones

enum MJRStatusTone {
    case accent, teal, success, warning, error, muted

    var color: Color {
        switch self {
        case .accent: return .mjrAccent
        case .teal: return .mjrAccent2
        case .success: return .mjrSuccess
        case .warning: return .mjrWarning
        case .error: return .mjrError
        case .muted: return .mjrMuted
        }
    }
}

// MARK: - Cards

/// The standard card container: secondary surface, 20pt radius, 1px border.
struct MJRCard<Content: View>: View {
    var content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(MJRSpacing.card)
            .mjrGlassCard(cornerRadius: MJRRadius.card)
            .overlay(RoundedRectangle(cornerRadius: MJRRadius.card).stroke(Color.mjrBorder, lineWidth: 1))
            .shadow(color: .black.opacity(0.10), radius: 12, y: 4)
    }
}

/// Compact stat card for dashboard headers (icon + label + value).
struct MJRStatCard: View {
    var icon: String
    var label: String
    var value: String
    var accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: icon).foregroundStyle(accent).font(.system(size: 16, weight: .semibold))
            Text(label).font(.mjrCaption).foregroundStyle(Color.mjrMuted)
            Text(value).font(.mjrTitle).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .mjrGlassCard(cornerRadius: MJRRadius.card)
        .overlay(RoundedRectangle(cornerRadius: MJRRadius.card).stroke(Color.mjrBorder, lineWidth: 1))
    }
}

// MARK: - Progress

/// Download progress bar with optional segment-boundary ticks. When segments
/// and a total are known the ticks sit at the real byte boundaries; otherwise
/// they divide the bar evenly. No explicit animation: the bar follows the
/// published progress without fighting list scrolling.
struct MJRProgressBar: View {
    var progress: Double
    var segments: [SegmentState] = []
    var totalBytes: Int64? = nil
    var failed: Bool = false

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.mjrSurfaceMuted)
                    .frame(height: 6)
                if failed {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.mjrError)
                        .frame(width: max(0, width * CGFloat(min(1, max(0, progress)))), height: 6)
                } else {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(LinearGradient(colors: [Color.mjrAccent, Color.mjrAccent2], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(0, width * CGFloat(min(1, max(0, progress)))), height: 6)
                }
                ForEach(dividerFractions.indices, id: \.self) { i in
                    Rectangle()
                        .fill(Color.mjrBackground)
                        .frame(width: 2, height: 6)
                        .offset(x: width * dividerFractions[i] - 1)
                }
            }
        }
        .frame(height: 6)
    }

    private var dividerFractions: [CGFloat] {
        guard segments.count > 1 else { return [] }
        if let total = totalBytes, total > 0 {
            var out: [CGFloat] = []
            for seg in segments.dropLast() {
                let end = seg.end >= 0 ? seg.end : total - 1
                let f = CGFloat(end + 1) / CGFloat(total)
                if f > 0.02 && f < 0.98 { out.append(f) }
            }
            return out
        }
        return (1..<segments.count).map { CGFloat($0) / CGFloat(segments.count) }
    }
}

// MARK: - Badges, headers, chips

struct MJRStatusBadge: View {
    var text: String
    var tone: MJRStatusTone

    var body: some View {
        Text(text)
            .font(.caption).fontWeight(.semibold)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(tone.color.opacity(0.16), in: Capsule())
            .foregroundStyle(tone.color)
    }
}

struct MJRSectionHeader: View {
    var title: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        HStack {
            Text(title).font(.mjrHeadline)
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle) {
                    MJRHaptics.tap()
                    action()
                }
                .font(.subheadline)
                .foregroundStyle(Color.mjrAccent)
            }
        }
    }
}

struct MJRChip: View {
    var title: String
    var selected: Bool
    var action: () -> Void

    var body: some View {
        Button {
            MJRHaptics.select()
            action()
        } label: {
            Text(title)
                .font(.subheadline).fontWeight(selected ? .semibold : .regular)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(selected ? Color.mjrAccent : Color.mjrSurfaceMuted, in: Capsule())
                .foregroundStyle(selected ? .white : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Buttons

struct MJRPrimaryButton: View {
    var title: String
    var systemImage: String?
    var action: () -> Void

    var body: some View {
        Button {
            MJRHaptics.tap()
            action()
        } label: {
            HStack(spacing: 6) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title).font(.headline)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color.mjrAccent, in: RoundedRectangle(cornerRadius: MJRRadius.control))
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }
}

struct MJRSecondaryButton: View {
    var title: String
    var systemImage: String?
    var action: () -> Void

    var body: some View {
        Button {
            MJRHaptics.tap()
            action()
        } label: {
            HStack(spacing: 6) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title).font(.headline)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color.mjrSurfaceMuted, in: RoundedRectangle(cornerRadius: MJRRadius.control))
            .foregroundStyle(Color.primary)
        }
        .buttonStyle(.plain)
    }
}

struct MJRIconButton: View {
    var systemImage: String
    var action: () -> Void

    var body: some View {
        Button {
            MJRHaptics.tap()
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
                .background(Color.mjrSurfaceMuted, in: RoundedRectangle(cornerRadius: 11))
                .foregroundStyle(Color.primary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - States

struct MJREmptyState: View {
    var icon: String
    var title: String
    var message: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.largeTitle)
                .foregroundStyle(Color.mjrMuted)
            Text(title).font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(Color.mjrMuted)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                MJRPrimaryButton(title: actionTitle, action: action)
                    .frame(maxWidth: 260)
                    .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity)
        .padding()
    }
}

struct MJRErrorState: View {
    var message: String
    var retryTitle: String = "Coba lagi"
    var retry: (() -> Void)?

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundStyle(Color.mjrError)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(Color.mjrMuted)
                .multilineTextAlignment(.center)
            if let retry {
                MJRSecondaryButton(title: retryTitle, systemImage: "arrow.counterclockwise", action: retry)
                    .frame(maxWidth: 260)
                    .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity)
        .padding()
    }
}

struct MJRLoadingState: View {
    var text: String

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text(text).font(.subheadline).foregroundStyle(Color.mjrMuted)
        }
        .frame(maxWidth: .infinity)
        .padding()
    }
}

// MARK: - Search, settings rows, tool/file/activity cards

struct MJRSearchField: View {
    @Binding var text: String
    var placeholder: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.mjrMuted)
            TextField(placeholder, text: $text)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Color.mjrMuted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Color.mjrSurfaceMuted, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct MJRSettingsRow<Trailing: View>: View {
    var icon: String
    var iconTint: Color
    var title: String
    var subtitle: String?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9)
                    .fill(iconTint.opacity(0.16))
                    .frame(width: 32, height: 32)
                Image(systemName: icon).foregroundStyle(iconTint).font(.system(size: 15, weight: .semibold))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(Color.mjrMuted)
                }
            }
            Spacer()
            trailing()
        }
        .padding(.vertical, 4)
    }
}

struct MJRToolCard: View {
    var icon: String
    var accent: Color
    var title: String
    var subtitle: String
    var action: () -> Void

    var body: some View {
        Button {
            MJRHaptics.tap()
            action()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(accent.opacity(0.16))
                        .frame(width: 44, height: 44)
                    Image(systemName: icon).foregroundStyle(accent).font(.system(size: 19, weight: .semibold))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).foregroundStyle(Color.primary)
                    Text(subtitle).font(.caption).foregroundStyle(Color.mjrMuted).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .mjrGlassCard(cornerRadius: MJRRadius.card)
            .overlay(RoundedRectangle(cornerRadius: MJRRadius.card).stroke(Color.mjrBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

struct MJRFileCard: View {
    var icon: String
    var accent: Color
    var name: String
    var meta: String

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11)
                    .fill(accent.opacity(0.16))
                    .frame(width: 42, height: 42)
                Image(systemName: icon).foregroundStyle(accent).font(.system(size: 17, weight: .semibold))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.body).lineLimit(1)
                Text(meta).font(.caption).foregroundStyle(Color.mjrMuted).lineLimit(1)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.mjrMuted)
        }
        .padding(12)
        .mjrGlassCard(cornerRadius: 16)
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.mjrBorder, lineWidth: 1))
    }
}

struct MJRActivityCard: View {
    var icon: String
    var accent: Color
    var title: String
    var detail: String
    var time: String
    var tone: MJRStatusTone

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(accent.opacity(0.16)).frame(width: 36, height: 36)
                Image(systemName: icon).foregroundStyle(accent).font(.system(size: 15, weight: .semibold))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(Color.mjrMuted).lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Circle().fill(tone.color).frame(width: 8, height: 8)
                Text(time).font(.caption).foregroundStyle(Color.mjrMuted)
            }
        }
        .padding(12)
        .mjrGlassCard(cornerRadius: 16)
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.mjrBorder, lineWidth: 1))
    }
}

/// Sheet content container: grabber + surface background. Use with
/// `.presentationDetents` at the call site.
struct MJRBottomSheet<Content: View>: View {
    var content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.mjrMuted.opacity(0.5))
                .frame(width: 36, height: 5)
                .padding(.top, 10)
                .padding(.bottom, 6)
            content
        }
        .background(Color.mjrBackground)
    }
}

// MARK: - Category tints (palette-disciplined)

extension DownloadCategory {
    var mjrTint: Color {
        switch self {
        case .all: return .mjrAccent
        case .video: return .mjrAccent
        case .music: return .mjrAccent2
        case .documents: return .mjrSuccess
        case .compressed: return .mjrWarning
        case .programs: return .mjrAccent
        case .images: return .mjrAccent2
        case .torrents: return .mjrWarning
        case .other: return .mjrMuted
        }
    }
}

// MARK: - iOS 26 Liquid Glass

/// Gaya kaca yang dipilih user di Pengaturan → Tampilan (lihat
/// MJRGlassStyle di Browser.swift). Helper kaca membaca pilihan
/// lewat EnvironmentKey supaya ganti pilihan langsung merender
/// ulang semua permukaan berkaca tanpa restart; ContentView
/// menanam nilainya dari store.browserSettings. Default .clear
/// menjaga tampilan lama untuk permukaan di luar pohon ContentView.
private struct MJRGlassStyleKey: EnvironmentKey {
    static let defaultValue: MJRGlassStyle = .clear
}

extension EnvironmentValues {
    var mjrGlassStyle: MJRGlassStyle {
        get { self[MJRGlassStyleKey.self] }
        set { self[MJRGlassStyleKey.self] = newValue }
    }
}

/// Lapisan buram di atas kaca Bening (v1.2.42, slider di Pengaturan
/// → Tampilan): 0 = bening penuh, 1 = lapisan material paling tebal.
/// Dibaca helper kaca lewat EnvironmentKey yang sama polanya dengan
/// gaya kaca; ContentView menanam nilainya dari store.browserSettings.
struct MJRGlassFrostKey: EnvironmentKey {
    static var defaultValue: Double = 0
}

extension EnvironmentValues {
    var mjrGlassFrost: Double {
        get { self[MJRGlassFrostKey.self] }
        set { self[MJRGlassFrostKey.self] = newValue }
    }
}

private struct MJRGlassCapsuleModifier: ViewModifier {
    @Environment(\.mjrGlassStyle) private var style
    @Environment(\.mjrGlassFrost) private var frost

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if style == .clear {
                content
                    .glassEffect(.clear, in: Capsule())
                    .overlay {
                        // Lapisan buram (v1.2.42): material tipis di
                        // atas kaca bening, tebalnya ikut slider —
                        // makin tebal, label di dalam pil makin
                        // terbaca. allowsHitTesting(false) supaya
                        // ketukan tetap sampai ke tombol di bawahnya.
                        if frost > 0 {
                            Capsule()
                                .fill(.ultraThinMaterial)
                                .opacity(frost)
                                .allowsHitTesting(false)
                        }
                    }
            } else {
                content.glassEffect(.regular, in: Capsule())
            }
        } else {
            content
                .overlay(Capsule().stroke(Color.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
        }
    }
}

private struct MJRGlassDiscModifier: ViewModifier {
    @Environment(\.mjrGlassStyle) private var style
    @Environment(\.mjrGlassFrost) private var frost

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if style == .clear {
                content
                    .glassEffect(.clear, in: Circle())
                    .overlay {
                        if frost > 0 {
                            Circle()
                                .fill(.ultraThinMaterial)
                                .opacity(frost)
                                .allowsHitTesting(false)
                        }
                    }
            } else {
                content.glassEffect(.regular, in: Circle())
            }
        } else {
            content
                .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
        }
    }
}

extension View {
    /// Pil kaca Liquid Glass ala iOS 26: glassEffect .clear (pilihan
    /// Bening) atau .regular (pilihan Reguler) di iOS 26+, tanpa
    /// latar material + garis sorot + bayangan di iOS lama. Dipakai
    /// dock seleksi Unduhan dan pil alamat browser; jangan pakai
    /// warna solid di atasnya.
    func mjrGlassCapsule() -> some View {
        modifier(MJRGlassCapsuleModifier())
    }

    /// Cakram kaca Liquid Glass ala iOS 26: glassEffect .clear atau
    /// .regular sesuai pilihan, di iOS 26+, tanpa latar material +
    /// garis sorot + bayangan di iOS lama. Dipakai tombol bundar
    /// floating navbar browser dan tombol Tools terpisah di tab bar.
    func mjrGlassDisc() -> some View {
        modifier(MJRGlassDiscModifier())
    }

    /// Kaca Liquid Glass untuk latar sheet: kaca asli di iOS 26+,
    /// material tipis di iOS lama. Dipakai SEMUA sheet aplikasi (menu,
    /// Pengaturan, DevTools, Riwayat, Bookmark, dll.) supaya latar sheet
    /// membiaskan tampilan di belakangnya, bukan slab susu bawaan sistem.
    /// Bentuk Rectangle: pembulatan sudut mengikuti bentuk sheet sistem
    /// sendiri. Isi List/Form tetap memakai latar sel bawaannya supaya
    /// teks panjang tetap terbaca — yang berkaca adalah latar sheet-nya.
    /// Kaca .regular (bukan .clear) supaya label tetap terbaca di atas
    /// halaman web apa pun.
    @ViewBuilder
    func mjrSheetGlass() -> some View {
        if #available(iOS 26.0, *) {
            self
                .presentationBackground(.clear)
                .background {
                    Rectangle()
                        .fill(.clear)
                        .glassEffect(.regular, in: Rectangle())
                        .ignoresSafeArea()
                }
        } else if #available(iOS 16.4, *) {
            self
                .presentationBackground(.clear)
                .background {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .ignoresSafeArea()
                }
        } else {
            self
                .background(.ultraThinMaterial, ignoresSafeAreaEdges: .all)
        }
    }

    /// Cakram kaca merah untuk aksi destruktif (tombol Hapus di dock):
    /// kaca bernuansa merah di iOS 26+, cakram merah solid di iOS lama.
    @ViewBuilder
    func mjrGlassDestructiveDisc() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(.red.opacity(0.55)), in: Circle())
        } else {
            self.background(Color.mjrError, in: Circle())
        }
    }
}
