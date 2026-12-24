#if os(tvOS)
import SwiftUI

/// The drop shadow of a rounded card, for its `background`.
///
/// `.shadow` on the card itself blurs the finished card again in every frame
/// that moves or resizes it, and an older Apple TV 4K falls behind once a few
/// rows of cards do that. This renders the same shadow once and stretches it
/// to fit each card.
struct TVCardShadow: View {
    struct Style: Hashable {
        let opacity: Double
        let radius: CGFloat
        let y: CGFloat

        /// Under the focused card.
        static let lift = Style(opacity: 0.45, radius: 18, y: 8)
        /// Under every episode thumbnail, so its edge shows on dark pages.
        static let thumbnail = Style(opacity: 0.2, radius: 8, y: 4)
        /// Added under the focused episode thumbnail.
        static let focusedThumbnail = Style(opacity: 0.5, radius: 20, y: 10)
    }

    let style: Style
    let cornerRadius: CGFloat

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if let image = Self.image(Key(style: style, cornerRadius: cornerRadius, scale: displayScale)) {
            Image(uiImage: image)
                .resizable(capInsets: capInsets)
                .padding(-style.reach)
                .accessibilityHidden(true)
        }
    }

    /// Everything but the two points in the middle keeps its size.
    private var capInsets: EdgeInsets {
        let cap = style.reach + style.side(cornerRadius: cornerRadius) / 2 - 1
        return EdgeInsets(top: cap, leading: cap, bottom: cap, trailing: cap)
    }

    // MARK: - Rendering

    private struct Key: Hashable {
        let style: Style
        let cornerRadius: CGFloat
        let scale: CGFloat
    }

    @MainActor private static var rendered: [Key: UIImage] = [:]

    /// The shadow alone. The area under the card is left clear, so the card's
    /// smoothed corners don't pick up a dark edge.
    @MainActor private static func image(_ key: Key) -> UIImage? {
        if let image = rendered[key] { return image }
        let shape = RoundedRectangle(cornerRadius: key.cornerRadius, style: .continuous)
        let side = key.style.side(cornerRadius: key.cornerRadius)
        let renderer = ImageRenderer(
            content: shape
                .fill(.black)
                .shadow(color: .black.opacity(key.style.opacity), radius: key.style.radius, y: key.style.y)
                .overlay { shape.inset(by: 1).fill(.black).blendMode(.destinationOut) }
                .frame(width: side, height: side)
                .padding(key.style.reach)
                .compositingGroup()
        )
        renderer.scale = key.scale
        let image = renderer.uiImage
        rendered[key] = image
        return image
    }
}

private extension TVCardShadow.Style {
    /// How far the shadow is drawn past the card, on every side.
    var reach: CGFloat { (radius * 2 + y).rounded(.up) }

    /// A card just large enough that the middle of each edge is out of reach
    /// of both corners, so stretching it matches a card of any larger size.
    func side(cornerRadius: CGFloat) -> CGFloat {
        ((cornerRadius * 1.6 + radius * 2) * 2 + 2).rounded(.up)
    }
}
#endif
