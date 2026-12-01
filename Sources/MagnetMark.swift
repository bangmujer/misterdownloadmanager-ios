import SwiftUI

/// A horseshoe magnet drawn with shapes, not an SF Symbol: both
/// "magnet" and "magnet.fill" render empty on the user's device
/// (verified 2026-12-01 in the Tools hub card and the Downloads
/// menu), so the torrent affordances would otherwise show a blank
/// circle. The U body takes `color`; the two pole tips are white,
/// like a real horseshoe magnet.
struct MagnetMark: View {
    var color: Color

    var body: some View {
        ZStack(alignment: .bottom) {
            HStack(alignment: .top, spacing: 10) {
                Capsule().fill(color).frame(width: 5, height: 14)
                Capsule().fill(color).frame(width: 5, height: 14)
            }
            Capsule().fill(color).frame(width: 20, height: 5)
            HStack(alignment: .top, spacing: 10) {
                Capsule().fill(.white).frame(width: 5, height: 5)
                Capsule().fill(.white).frame(width: 5, height: 5)
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(width: 20, height: 14)
    }
}
