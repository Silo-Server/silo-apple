#if !os(tvOS)
import SwiftUI

/// Horizontal rail of trailer / extra cards for the phone detail pages.
///
/// Pure presentation: the entries arrive with the `ItemDetail` the page
/// already loaded (`TrailerRail.entries` owns the merge and filter rules)
/// and every tap is handed straight back to the caller. The section header
/// lives in here so an item with no trailers renders nothing at all rather
/// than an orphaned title — the same reason `PhoneSimilarRail` owns its
/// header.
struct PhoneTrailersRail: View {
    let entries: [TrailerRailEntry]
    let onSelect: (TrailerRailEntry) -> Void

    @State private var uiCustomization = UICustomizationPreferences.shared

    /// Matched to `PhoneEpisodeRail`, Poster Size included, so the two
    /// landscape rails that can share an episode page line up card-for-card.
    private var cardWidth: CGFloat { 240 * uiCustomization.cardPresentation.posterSize.scale }
    private var thumbnailHeight: CGFloat { cardWidth * 9 / 16 }
    private let cardSpacing: CGFloat = 14
    private let thumbnailCornerRadius: CGFloat = 8

    @Environment(\.locale) private var locale

    var body: some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                PhoneSectionHeader(title: AppLanguage.string(.detailTrailers, locale: locale))
                    .padding(.horizontal, SiloTheme.safePadding)
                rail
            }
        }
    }

    private var rail: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: cardSpacing) {
                ForEach(entries) { entry in
                    PhoneTrailerCard(
                        entry: entry,
                        cardWidth: cardWidth,
                        thumbnailHeight: thumbnailHeight,
                        thumbnailCornerRadius: thumbnailCornerRadius,
                        onSelect: { onSelect(entry) }
                    )
                }
            }
            .scrollTargetLayout()
            .padding(.vertical, 4)
            .phoneMediaRailBounds()
            .mouseDragScrolling()
        }
        .contentMargins(.horizontal, SiloTheme.safePadding, for: .scrollContent)
        .mediaRailScrolling()
    }
}

// MARK: - Section wrapper

/// The rail plus the platform-specific handling of a remote card tap.
///
/// Both phone detail screens embed this instead of `PhoneTrailersRail`
/// directly: a remote trailer is handed to the YouTube app with the same
/// deep link used on tvOS, then falls back to the public watch page when no
/// installed app handles it. A viewer who cancels the system's prompt to open
/// YouTube stays in Silo. That branch would otherwise be copied into
/// `MovieDetailContent` and `SeriesDetailContent` verbatim. Local extras are
/// ordinary playback targets, so those taps continue up to the detail view
/// that owns the player presentation.
struct PhoneTrailersSection: View {
    let entries: [TrailerRailEntry]
    let onPlayExtra: (_ contentId: String) -> Void

    @Environment(\.openURL) private var openURL

    var body: some View {
        PhoneTrailersRail(entries: entries, onSelect: handleSelection)
    }

    private func handleSelection(_ entry: TrailerRailEntry) {
        switch entry {
        case .local(let extra):
            onPlayExtra(extra.contentId)
        case .remote(let video):
            openRemoteTrailer(siteKey: video.siteKey)
        }
    }

    private func openRemoteTrailer(siteKey: String) {
        guard let appURL = TrailerRail.youtubeDeepLinkURL(siteKey: siteKey),
              let webURL = TrailerRail.youtubeWatchURL(siteKey: siteKey) else {
            return
        }

        openURL(appURL) { accepted in
            guard !accepted else { return }
            #if os(iOS)
            // "Not accepted" also covers a viewer who cancelled the system's
            // prompt to open YouTube. An app that handles the link is
            // installed in that case, and opening the watch page would take
            // them out of Silo after they said no. `canOpenURL` needs
            // `youtube` in the Info.plist's `LSApplicationQueriesSchemes`.
            guard !UIApplication.shared.canOpenURL(appURL) else { return }
            #endif
            openURL(webURL)
        }
    }
}

// MARK: - Card

private struct PhoneTrailerCard: View {
    let entry: TrailerRailEntry
    let cardWidth: CGFloat
    let thumbnailHeight: CGFloat
    let thumbnailCornerRadius: CGFloat
    let onSelect: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 8) {
                thumbnail
                VStack(alignment: .leading, spacing: 4) {
                    Text(kindLabel)
                        .siloScaledFont(size: 10, weight: .bold, relativeTo: .caption2)
                        .tracking(1.0)
                        .foregroundColor(.siloOnSurface.opacity(0.55))

                    Text(entry.title)
                        .siloScaledFont(size: 14, weight: .semibold, relativeTo: .subheadline)
                        .foregroundColor(.siloOnSurface.opacity(0.92))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .multilineTextAlignment(.leading)

                    if let durationLabel {
                        Text(durationLabel)
                            .siloScaledFont(size: 12, weight: .medium, relativeTo: .caption)
                            .foregroundColor(.siloSecondaryText)
                            .lineLimit(1)
                    }
                }
                // The card doesn't widen with the text, so past AX3 a
                // single word such as "FEATURETTE" would no longer fit a line.
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            }
            .frame(width: cardWidth, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(.detailTrailerCardDescription(entry.title, ExtraKindLabels.label(for: entry.kind))))
    }

    // MARK: - Thumbnail

    private var thumbnail: some View {
        ZStack {
            artwork
            playGlyph
        }
        .frame(width: cardWidth, height: thumbnailHeight)
        .clipShape(RoundedRectangle(cornerRadius: thumbnailCornerRadius))
    }

    @ViewBuilder
    private var artwork: some View {
        if let thumbnailURL = entry.thumbnailURL {
            // YouTube's `hqdefault` still is 4:3 with letterbox bars; a
            // fill-mode crop to 16:9 removes them almost exactly.
            AsyncImageView(
                url: thumbnailURL,
                thumbhash: entry.thumbhash,
                targetSize: CGSize(width: cardWidth, height: thumbnailHeight),
                contentMode: .fill,
                placeholderSymbol: nil
            )
            .frame(width: cardWidth, height: thumbnailHeight)
            .clipped()
        } else {
            // A local extra the server has no image for yet gets the
            // surface tile plus the shared play glyph.
            Rectangle()
                .fill(Color.siloSurfaceElevated)
                .frame(width: cardWidth, height: thumbnailHeight)
        }
    }

    private var playGlyph: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.45))
                .frame(width: 36, height: 36)
            Image(systemName: "play.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.white)
        }
    }

    // MARK: - Derived data

    private var kindLabel: String {
        ExtraKindLabels.label(for: entry.kind).uppercased(with: locale)
    }

    /// Local extras are real files, so the scanner knows their runtime.
    /// Remote provider references carry no duration at all.
    private var durationLabel: String? {
        guard case .local(let extra) = entry,
              let seconds = extra.durationSeconds, seconds > 0
        else { return nil }
        return PlayerTimeFormatter.formatHMS(Double(seconds))
    }
}
#endif
