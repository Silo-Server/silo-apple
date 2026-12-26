import SwiftUI

/// How a now-playing bar renders its background.
/// - `.card`: the bar draws its own translucent rounded card (used when it sits
///   loose above a plain tab bar / sidebar — the iOS 18 fallback and iPad/macOS).
/// - `.accessory`: chromeless — the host (iOS 26 `tabViewBottomAccessory`) provides
///   the Liquid Glass background, so the bar must not draw its own card.
enum NowPlayingBarStyle {
    case card
    case accessory
}

extension EnvironmentValues {
    @Entry var nowPlayingAccessoryIsInline = false
}

#if os(iOS)
/// Bridges the iOS 26 system accessory placement into an app-owned environment
/// value that is safe to read on iOS 18.
@available(iOS 26.0, *)
struct NowPlayingAccessoryPlacementReader: ViewModifier {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    func body(content: Content) -> some View {
        content.environment(\.nowPlayingAccessoryIsInline, placement == .inline)
    }
}
#endif

#if os(iOS)
/// The poster in a video bar: 2:3, sized to sit inside it. The system
/// accessory has a fixed height (about 48pt expanded, less when inline) and
/// clips anything taller, so only the self-sizing card gets the full size.
struct NowPlayingPosterThumb: View {
    let slot: SiloControlArtworkSlot?
    let style: NowPlayingBarStyle
    @State private var spoilers = EpisodeSpoilerPreferences.shared
    @Environment(\.nowPlayingAccessoryIsInline) private var isInline

    private var size: CGSize {
        if isInline { return CGSize(width: 22, height: 33) }
        if style == .accessory { return CGSize(width: 24, height: 36) }
        return CGSize(width: 34, height: 50)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: style == .accessory ? 4 : 6, style: .continuous)
        if let slot, !slot.url.isEmpty {
            AsyncImageView(url: slot.url, contentMode: .fill)
                .episodeSpoilerBlur(slot.hidesSpoiler(with: spoilers.settings))
                .frame(width: size.width, height: size.height)
                .clipShape(shape)
        } else {
            shape
                .fill(Color.siloSurfaceElevated)
                .frame(width: size.width, height: size.height)
                .overlay {
                    Image(systemName: "tv")
                        .font(isInline ? .caption2 : .body)
                        .foregroundStyle(Color.siloSecondaryText)
                }
        }
    }
}
#endif

/// Applies (or omits) the rounded translucent card behind a now-playing bar.
struct NowPlayingBarChrome: ViewModifier {
    let style: NowPlayingBarStyle

    func body(content: Content) -> some View {
        switch style {
        case .card:
            content
                .siloGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.siloOutline, lineWidth: 1)
                )
        case .accessory:
            content
        }
    }
}
