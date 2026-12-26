#if os(tvOS)
import SwiftUI

/// The root hero's color wash, and a framed cover's glow and shadow, rendered
/// on the GPU in extended-linear precision and dithered by `ShaderLibrary.siloDither`
/// so wide near-black ramps stay band-free without CPU float bitmaps.
struct TVHeroAmbientWash: View {
    /// The framed cover the hero is showing.
    struct Cover: Equatable {
        let url: String
        let aspect: MediaCardAspect
    }

    let tints: HeroBackdropPalette.Tints
    let isVisible: Bool
    let includesTopTrailing: Bool
    /// Draws this cover's glow and shadow into the wash.
    let cover: Cover?
    /// False for the first paint and under Reduce Motion: changes snap.
    let animatesChanges: Bool
    let crossfadeDuration: Double

    @Environment(\.displayScale) private var displayScale

    private static let glowScale: CGFloat = 1.12
    private static let glowRadius: CGFloat = 36
    private static let glowOpacity: Double = 0.55
    private static let shadowOpacity: Double = 0.6
    private static let shadowRadius: CGFloat = 35
    private static let shadowOffsetY: CGFloat = 18

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                Color.siloBackground

                TVBackdropCornerWash(
                    corners: tints.corners,
                    includesTopTrailing: includesTopTrailing,
                    isVisible: isVisible
                )
                .animation(animatesChanges ? .easeInOut(duration: crossfadeDuration) : nil, value: tints)
                .animation(animatesChanges ? .easeInOut(duration: 0.24) : nil, value: isVisible)

                if isVisible, let cover {
                    let frame = TVRootHeroBackdrop.coverFrame(for: cover.aspect, canvas: geometry.size)
                    let glowSize = CGSize(
                        width: frame.width * Self.glowScale,
                        height: frame.height * Self.glowScale
                    )
                    AsyncImageView(
                        url: cover.url,
                        targetSize: CGSize(width: 96, height: 96),
                        contentMode: .fill,
                        placeholderStyle: .clear,
                        placeholderSymbol: nil
                    )
                    .frame(width: glowSize.width, height: glowSize.height)
                    .blur(radius: Self.glowRadius)
                    .opacity(Self.glowOpacity)
                    .position(x: frame.midX, y: frame.midY)
                    .id(cover.url)
                    .transition(.opacity)

                    RoundedRectangle(cornerRadius: TVRootHeroBackdrop.coverCornerRadius, style: .continuous)
                        .fill(Color.black)
                        .frame(width: frame.width, height: frame.height)
                        .shadow(
                            color: Color.black.opacity(Self.shadowOpacity),
                            radius: Self.shadowRadius,
                            x: 0,
                            y: Self.shadowOffsetY
                        )
                        .position(x: frame.midX, y: frame.midY)
                        .transition(.opacity)
                }
            }
            .animation(animatesChanges ? .easeInOut(duration: crossfadeDuration) : nil, value: cover)
            .drawingGroup(opaque: true, colorMode: .extendedLinear)
            .colorEffect(ShaderLibrary.siloDither(.float(Float(displayScale))))
        }
    }
}
#endif
