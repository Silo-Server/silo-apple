#if os(tvOS)
import SwiftUI

extension EnvironmentValues {
    /// A dialog opened from this menu stands over it.
    @Entry var isBehindPlayerDialog = false
}

extension View {
    /// The chrome of every panel and dialog the Apple TV player draws over
    /// the picture: player glass in a 28pt rounded rectangle, a hairline
    /// edge, and a drop shadow that lifts it off a black frame. Low-power
    /// TVs get the flat translucent fill `siloPlayerGlass` falls back to.
    /// `isDialog` is the stronger edge and shadow of a modal over the HUD.
    func tvPlayerGlassPanel(isDialog: Bool = true, tint: Color? = nil) -> some View {
        modifier(TVPlayerGlassPanel(isDialog: isDialog, tint: tint))
    }
}

/// Glass keeps drawing its edge and blur at any opacity, so a menu behind its
/// own dialog goes without.
private struct TVPlayerGlassPanel: ViewModifier {
    let isDialog: Bool
    let tint: Color?
    @Environment(\.isBehindPlayerDialog) private var isBehindDialog

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        content
            .background {
                if !isBehindDialog {
                    Color.clear.siloPlayerGlass(in: shape, tint: tint)
                        .overlay(shape.stroke(Color.white.opacity(isDialog ? 0.18 : 0.14), lineWidth: 1))
                        .shadow(color: .black.opacity(isDialog ? 0.6 : 0.5), radius: isDialog ? 26 : 20, y: isDialog ? 14 : 10)
                }
            }
    }
}
#endif
