import SwiftUI

/// Shade the elapsed portion behind the label, clipped to the button's outline.
struct PlaybackButtonBackground: View {
    let progress: Double?
    var base: Color = .white
    var shade: Color = .black.opacity(0.23)

    var body: some View {
        base.overlay {
            if let progress, progress.isFinite, progress > 0 {
                shade.scaleEffect(x: min(1, progress), y: 1, anchor: .leading)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
