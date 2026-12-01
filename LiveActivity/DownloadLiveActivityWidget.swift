import ActivityKit
import SwiftUI
import WidgetKit

/// Widget extension Live Activity unduhan: Dynamic Island (iPhone
/// dengan pulau dinamis) + tampilan Lock Screen. Tidak ada logika
/// unduhan di sini — semua state datang dari
/// `DownloadActivityAttributes` yang dikirim app utama lewat
/// ActivityKit.
///
/// Satu activity aktif dalam satu waktu (unduhan yang sedang
/// berjalan, atau yang terjeda kalau activity sudah hidup); app
/// utama yang memulai, memperbarui, dan mengakhirinya. Extension
/// ini hanya menggambar.
@main
struct DownloadLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        DownloadLiveActivityWidget()
    }
}

struct DownloadLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            lockScreenView(context: context)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Text(context.state.percentText)
                        .font(.title3.bold())
                        .monospacedDigit()
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.title3)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(context.state.displayFileName)
                            .lineLimit(1)
                            .font(.footnote)
                        ProgressView(value: context.state.progress)
                        Text(context.state.detailText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                Text(context.state.percentText)
                    .font(.caption.bold())
                    .monospacedDigit()
            } compactTrailing: {
                ProgressView(value: context.state.progress)
                    .progressViewStyle(.circular)
                    .frame(width: 20, height: 20)
            } minimal: {
                Image(systemName: "arrow.down.circle.fill")
            }
        }
    }

    private func lockScreenView(
        context: ActivityViewContext<DownloadActivityAttributes>
    ) -> some View {
        // Opsi B (pilihan user, 1 Des 2026): pil status, baris nama +
        // persen besar, bar progres tebal, baris tiga info
        // (kecepatan · sisa waktu · ukuran).
        let state = context.state
        // `return` eksplisit: body multi-statement (let + VStack)
        // tidak bisa implicit return — ini yang menggagalkan
        // compile run #290 (v1.0.21).
        return VStack(alignment: .leading, spacing: 8) {
            Text(state.stateText)
                .font(.caption2.bold())
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(state.speedBytesPerSec > 0 ? Color.blue : Color.gray))
                .foregroundStyle(.black)
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.title3)
                Text(state.displayFileName)
                    .lineLimit(1)
                    .font(.headline)
                Spacer()
                Text(state.percentText)
                    .font(.title2.bold())
                    .monospacedDigit()
            }
            progressBar(progress: state.progress, height: 8)
            HStack {
                Text(state.speedText)
                Spacer()
                Text(state.etaText)
                Spacer()
                Text(state.sizeText)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
        .padding()
    }

    private func progressBar(progress: Double, height: CGFloat) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: height / 2)
                    .fill(Color.white.opacity(0.2))
                RoundedRectangle(cornerRadius: height / 2)
                    .fill(Color.blue)
                    .frame(width: max(0, proxy.size.width * CGFloat(min(max(progress, 0), 1))))
            }
        }
        .frame(height: height)
    }
}
