#if os(tvOS)
import SwiftUI

/// Only reserve the space the visible menu needs in the channel footer.
/// A picker or Stats can extend beyond its presenting pane.
struct TVPlayerMenuWidth: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

extension View {
    /// The chrome of every panel and dialog the Apple TV player draws over
    /// the picture: player glass in a 28pt rounded rectangle, a hairline
    /// edge, and a drop shadow that lifts it off a black frame. Low-power
    /// TVs get the flat translucent fill `siloPlayerGlass` falls back to.
    /// `isDialog` is the stronger edge and shadow of a modal over the HUD.
    func tvPlayerGlassPanel(isDialog: Bool = true, tint: Color? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        return siloPlayerGlass(in: shape, tint: tint)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: TVPlayerMenuWidth.self, value: geometry.size.width)
                }
            }
            .overlay(shape.stroke(Color.white.opacity(isDialog ? 0.18 : 0.14), lineWidth: 1))
            .shadow(color: .black.opacity(isDialog ? 0.6 : 0.5), radius: isDialog ? 26 : 20, y: isDialog ? 14 : 10)
    }
}
#endif
