#if os(tvOS)
import SwiftUI

struct TVCardFocusButtonStyle: ButtonStyle {
    var scale: CGFloat = 1.05
    var focusedShadowOpacity: Double = 0.45
    var focusedShadowRadius: CGFloat = 18
    var focusedShadowY: CGFloat = 8
    var unfocusedShadowOpacity: Double = 0.3
    var unfocusedShadowRadius: CGFloat = 8
    var unfocusedShadowY: CGFloat = 4

    func makeBody(configuration: Configuration) -> some View {
        TVCardFocusButtonStyleBody(
            configuration: configuration,
            focusedScale: scale,
            focusedShadowOpacity: focusedShadowOpacity,
            focusedShadowRadius: focusedShadowRadius,
            focusedShadowY: focusedShadowY,
            unfocusedShadowOpacity: unfocusedShadowOpacity,
            unfocusedShadowRadius: unfocusedShadowRadius,
            unfocusedShadowY: unfocusedShadowY
        )
    }
}

private struct TVCardFocusButtonStyleBody: View {
    let configuration: ButtonStyleConfiguration
    let focusedScale: CGFloat
    let focusedShadowOpacity: Double
    let focusedShadowRadius: CGFloat
    let focusedShadowY: CGFloat
    let unfocusedShadowOpacity: Double
    let unfocusedShadowRadius: CGFloat
    let unfocusedShadowY: CGFloat

    @Environment(\.isFocused) private var hasFocus
    @Environment(\.isTVMenuOpen) private var isMenuOpen
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isFocused: Bool { hasFocus || isMenuOpen }

    var body: some View {
        configuration.label
            .scaleEffect(currentScale)
            .shadow(
                color: .black.opacity(isFocused ? focusedShadowOpacity : unfocusedShadowOpacity),
                radius: isFocused ? focusedShadowRadius : unfocusedShadowRadius,
                y: isFocused ? focusedShadowY : unfocusedShadowY
            )
            .focusEffectDisabled()
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: configuration.isPressed)
    }

    private var currentScale: CGFloat {
        guard !reduceMotion else { return 1 }
        let base = isFocused ? focusedScale : 1
        return configuration.isPressed ? base * 0.97 : base
    }
}

/// The white outline that marks a focused card, and the Series row's
/// current episode.
enum TVCardOutline {
    static let lineWidth: CGFloat = 4
    static let opacity: Double = 0.7
}

/// Stands in for tvOS's `.card` style: a small lift with a white outline
/// instead of the system's glass highlight and parallax.
struct TVCardOutlineButtonStyle: ButtonStyle {
    /// Matches `TVCardFocusButtonStyle`'s default, used by the detail rails.
    static let scale: CGFloat = 1.05

    var cornerRadius: CGFloat = SiloTheme.cornerRadius

    /// How far focused artwork of `height` extends below its layout frame.
    static func focusedOverhang(forHeight height: CGFloat) -> CGFloat {
        (scale - 1) / 2 * height
    }

    func makeBody(configuration: Configuration) -> some View {
        TVCardOutlineButtonStyleBody(configuration: configuration, cornerRadius: cornerRadius)
    }
}

private struct TVCardOutlineButtonStyleBody: View {
    let configuration: ButtonStyleConfiguration
    let cornerRadius: CGFloat

    @Environment(\.isFocused) private var hasFocus
    @Environment(\.isTVMenuOpen) private var isMenuOpen

    var body: some View {
        configuration.label
            .modifier(TVCardOutlineModifier(
                isFocused: hasFocus || isMenuOpen, isPressed: configuration.isPressed, cornerRadius: cornerRadius
            ))
            .focusEffectDisabled()
    }
}

/// What `TVCardOutlineButtonStyle` draws, for cards that aren't buttons.
struct TVCardOutlineModifier: ViewModifier {
    let isFocused: Bool
    let isPressed: Bool
    var cornerRadius: CGFloat = SiloTheme.cornerRadius

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .tvFocusRing(isFocused: isFocused, cornerRadius: cornerRadius)
            .tvCardLift(isFocused: isFocused, isPressed: isPressed, cornerRadius: cornerRadius)
            .animation(
                reduceMotion ? nil : .easeOut(duration: SiloTheme.fastDuration),
                value: isFocused
            )
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isPressed)
    }
}

enum TVCardCaption {
    /// Visible space kept between a focused poster and its title.
    static let focusedClearance: CGFloat = 8
    /// Unfocused captions dim well back so the focused one stands out.
    static let unfocusedTitleOpacity: Double = 0.45
    static let unfocusedSubtitleOpacity: Double = 0.32
}

/// With Reduce Motion on, cards don't lift, so the caption stays put; the
/// glow keeps its fade.
private struct TVCardCaptionFocusModifier: ViewModifier {
    let isFocused: Bool
    let drop: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if AppleDecodeCapabilities.isAppleTVHD {
            content
        } else {
            content
                .shadow(color: .white.opacity(isFocused ? 0.22 : 0), radius: 8)
                .shadow(color: .white.opacity(isFocused ? 0.12 : 0), radius: 3)
                .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
                .offset(y: isFocused && !reduceMotion ? drop : 0)
                .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
        }
    }
}

/// The focused card's lift and shadow, shared by `TVCardOutlineButtonStyle`
/// and the Series episode row. Callers own the animation. With Reduce Motion
/// on, cards don't scale; the shadow and outline still mark focus.
private struct TVCardLiftModifier: ViewModifier {
    let isFocused: Bool
    let isPressed: Bool
    let cornerRadius: CGFloat?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if AppleDecodeCapabilities.isAppleTVHD {
            // Keep the focused border and bright title, without animating
            // two large textures and their shadows on every remote press.
            content.scaleEffect(isPressed && !reduceMotion ? 0.97 : 1)
        } else if let cornerRadius {
            content
                .background {
                    TVCardShadow(style: .lift, cornerRadius: cornerRadius)
                        .opacity(isFocused ? 1 : 0)
                }
                .scaleEffect(scale)
        } else {
            let shadow = TVCardShadow.Style.lift
            content
                .scaleEffect(scale)
                .shadow(
                    color: .black.opacity(isFocused ? shadow.opacity : 0),
                    radius: isFocused ? shadow.radius : 0,
                    y: isFocused ? shadow.y : 0
                )
        }
    }

    private var scale: CGFloat {
        guard !reduceMotion else { return 1 }
        let base = isFocused ? TVCardOutlineButtonStyle.scale : 1
        return isPressed ? base * 0.97 : base
    }
}

extension View {
    /// Pass the `cornerRadius` of a solid, rounded card so its shadow can be
    /// a `TVCardShadow`. Otherwise it's traced from what the card draws.
    func tvCardLift(isFocused: Bool, isPressed: Bool = false, cornerRadius: CGFloat? = nil) -> some View {
        modifier(TVCardLiftModifier(isFocused: isFocused, isPressed: isPressed, cornerRadius: cornerRadius))
    }

    func tvFocusRing(
        isFocused: Bool,
        cornerRadius: CGFloat,
        lineWidth: CGFloat = TVCardOutline.lineWidth
    ) -> some View {
        overlay(
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(
                    Color.white.opacity(isFocused ? TVCardOutline.opacity : 0),
                    lineWidth: isFocused ? lineWidth : 0
                )
        )
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }

    /// Focused card title: brighter than its dimmed neighbours. The weight
    /// stays fixed so a truncated title doesn't reflow on focus. Pair with
    /// `tvCardSubtitleFocus` and `tvCardCaptionFocus` so the whole caption
    /// highlights as one block.
    func tvCardTitleFocus(isFocused: Bool) -> some View {
        foregroundStyle(
            isFocused
                ? Color.white
                : Color.siloOnSurface.opacity(TVCardCaption.unfocusedTitleOpacity)
        )
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }

    /// A card's second caption line (year, count, episode) follows the
    /// title's highlight.
    func tvCardSubtitleFocus(isFocused: Bool) -> some View {
        foregroundStyle(
            isFocused
                ? Color.white.opacity(0.92)
                : Color.siloOnSurface.opacity(TVCardCaption.unfocusedSubtitleOpacity)
        )
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }

    /// Highlights a focused card's whole caption block with a soft glow and
    /// drops it clear of the grown artwork so it never touches the poster.
    /// `posterOverhang` is how far the focused artwork extends below its
    /// layout frame; `spacing` is the card's poster-to-caption gap. Resting
    /// layout is unchanged. Don't clip the caption, or the glow is cut off.
    func tvCardCaptionFocus(
        isFocused: Bool,
        posterOverhang: CGFloat,
        spacing: CGFloat
    ) -> some View {
        modifier(TVCardCaptionFocusModifier(
            isFocused: isFocused,
            drop: max(0, posterOverhang + TVCardCaption.focusedClearance - spacing)
        ))
    }

    /// Lands d-pad entry into a rail on `id` instead of the geometrically
    /// nearest card; `.userInitiated` priority is what lets `defaultFocus`
    /// win over proximity. No-op while `id` is nil (loading or empty).
    @ViewBuilder
    func tvDefaultFocus(_ id: String?, in binding: FocusState<String?>.Binding) -> some View {
        if let id {
            defaultFocus(binding, id, priority: .userInitiated)
        } else {
            self
        }
    }

    /// Binds a card to its parent's `@FocusState` when the parent supplies
    /// one, so the parent can route default focus onto it.
    @ViewBuilder
    func tvFocused(_ binding: FocusState<String?>.Binding?, equals id: String?) -> some View {
        if let binding, let id {
            focused(binding, equals: id)
        } else {
            self
        }
    }
}
#endif
