import SwiftUI

/// First-load placeholders in the geometry of poster grids and rows: quiet
/// static fills, no shimmer, replaced in place by the real cards. `aspect`
/// matches the cards that will replace them: square for audiobook covers.
/// Each card keeps room for its title and year, so later rows sit where the
/// real ones will.
struct PosterSkeletonCard: View {
    var aspect: MediaCardAspect = .poster

    var body: some View {
        let size = aspect.artworkSize(width: 1)
        VStack(spacing: SkeletonCardCaption.artworkSpacing) {
            RoundedRectangle(cornerRadius: SiloTheme.cornerRadius, style: .continuous)
                .fill(Color.white.opacity(0.09))
                .aspectRatio(size.width / size.height, contentMode: .fit)
            SkeletonCardCaption()
        }
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
    }
}

/// Section rows of poster placeholders, for row-based pages still loading.
struct PosterRowsSkeleton: View {
    var rowCount = 3
    var cardCount = 6
    var aspect: MediaCardAspect = .poster
    #if os(iOS)
    @Environment(\.homeFeedCardWidths) private var cardWidths
    #endif

    /// The size `SectionRow` gives its poster and square cards.
    private var cardSize: CGSize {
        #if os(iOS)
        MediaCard.artworkSize(cardWidthOverride: cardWidths?.poster, aspect: aspect)
        #else
        MediaCard.artworkSize(cardWidthOverride: nil, aspect: aspect)
        #endif
    }

    var body: some View {
        let cardSize = cardSize
        VStack(alignment: .leading, spacing: SiloTheme.largePadding) {
            ForEach(0..<rowCount, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 12) {
                    SkeletonCaptionLine(font: .siloHeadline, fraction: 1, opacity: 0.14)
                        .frame(width: 140)
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(0..<cardCount, id: \.self) { _ in
                            VStack(spacing: SkeletonCardCaption.artworkSpacing) {
                                RoundedRectangle(cornerRadius: SiloTheme.cornerRadius, style: .continuous)
                                    .fill(Color.white.opacity(0.09))
                                    .frame(height: cardSize.height)
                                SkeletonCardCaption()
                            }
                            .frame(width: cardSize.width)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, SiloTheme.padding)
        // Zero minimums let the frame shrink below the rows' natural size;
        // without them six phone posters widen the whole page and it centers
        // the skeleton off the leading edge, as `RequestRailSkeleton` did.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        #if os(iOS)
        // Let posters continue beneath the Duo’s vertical tab bar.
        .ignoresSafeArea(.container, edges: .trailing)
        #endif
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(.commonLoading))
    }
}

/// Placeholders for a poster card's title and year, in the card's caption
/// fonts, spacing, and alignment.
private struct SkeletonCardCaption: View {
    #if os(tvOS)
    /// `TVMediaCard` centers its caption 16 points under the artwork.
    static let artworkSpacing: CGFloat = 16
    private let alignment = Alignment.center
    private let titleFont = Font.siloPosterTitle
    private let metadataFont = Font.siloPosterMetadata
    #else
    /// `PosterCardLayout` sets its caption 4 points under the artwork.
    static let artworkSpacing: CGFloat = 4
    private let alignment = Alignment.leading
    private var titleFont: Font { .siloCardTitle }
    private var metadataFont: Font { .siloCardMetadata }
    #endif

    var body: some View {
        VStack(spacing: 4) {
            SkeletonCaptionLine(font: titleFont, fraction: 0.76, opacity: 0.12, alignment: alignment)
            SkeletonCaptionLine(font: metadataFont, fraction: 0.38, opacity: 0.08, alignment: alignment)
        }
    }
}

/// A caption line's placeholder: a quiet bar on a hidden line of `font`, so
/// it is exactly as tall as the text that will replace it at any text size.
/// The bar spans `fraction` of the available width.
private struct SkeletonCaptionLine: View {
    let font: Font
    let fraction: CGFloat
    let opacity: Double
    var alignment: Alignment = .leading

    var body: some View {
        Text(verbatim: "Ag")
            .font(font)
            .hidden()
            .frame(maxWidth: .infinity)
            .overlay {
                GeometryReader { proxy in
                    Capsule()
                        .fill(Color.white.opacity(opacity))
                        .frame(width: proxy.size.width * fraction, height: max(proxy.size.height - 6, 0))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                }
            }
    }
}
