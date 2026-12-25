#if !os(tvOS)
import SwiftUI

// MARK: - Metrics

/// Layout constants for Home and library recommendation shelves.
enum HomeFeedMetrics {
    /// The app-wide poster width, so Home's rows match every other page.
    static let posterWidth: CGFloat = SiloTheme.posterCardWidth
    /// 16:9 still used by resume rows — matches `SiloTheme.thumbnailCardWidth`.
    static let stillWidth: CGFloat = SiloTheme.thumbnailCardWidth
    /// Runway under the last row so captions clear the floating tab bar.
    static let bottomRunway: CGFloat = 96

    static let posterRadius: CGFloat = SiloTheme.posterCornerRadius
    static let stillRadius: CGFloat = SiloTheme.stillCornerRadius

    /// Screen gutter. Matches `SiloTheme.safePadding` so variants stay
    /// aligned with the rest of the app's chrome.
    static let gutter: CGFloat = 16
    static let cardSpacing: CGFloat = 10
    /// Row-to-row gap.
    static let sectionSpacing: CGFloat = 30
    /// Header baseline to the top of the artwork.
    static let headerGap: CGFloat = 12
}

/// Card widths horizontal rails use in place of `HomeFeedMetrics`'s compact
/// phone widths, before the Poster Size setting. Nil on compact-width phones
/// and closed Duo; populated on expanded regular×regular screens (Open Duo in
/// portrait/landscape and iPad).
struct HomeFeedCardWidths: Equatable {
    var still: CGFloat
    var poster: CGFloat

    /// Narrowest a resume still gets, so its progress rail stays readable.
    static let minimumStillWidth: CGFloat = 160
    /// Minimum container width that uses the wider landscape/tablet cards
    /// (Open Duo landscape `951pt`, iPad portrait/landscape). Narrower regular
    /// screens (Open Duo portrait `669pt`, narrow iPad splits) use the
    /// portrait expanded tier.
    static let wideExpandedMinimumWidth: CGFloat = 740
    /// Poster width on Open Duo portrait (`669pt`): four full bold posters fit
    /// cleanly across the inner display.
    static let expandedPortraitPosterWidth: CGFloat = 152
    /// Still width on Open Duo portrait (`669pt`): two large stills plus a
    /// clear scroll peek of the third, staying larger than closed Duo.
    static let expandedPortraitStillWidth: CGFloat = 276
    /// Poster width on wide expanded screens (Open Duo landscape `951pt`,
    /// iPad): five full posters sit clear of the Duo vertical rail with a
    /// sixth peeking behind it.
    static let expandedLandscapePosterWidth: CGFloat = 158
    /// Still width on wide expanded screens (Open Duo landscape, iPad): three
    /// full cinematic stills across the landscape Duo display.
    static let expandedLandscapeStillWidth: CGFloat = 288

    /// Resolves adaptive card widths for expanded regular×regular iOS windows
    /// (Open iPhone Duo and iPad); returns nil for compact phone widths so
    /// standard phones and closed Duo keep `HomeFeedMetrics`'s phone sizes.
    static func expanded(
        containerSize: CGSize,
        horizontalSizeClass: UserInterfaceSizeClass?,
        verticalSizeClass: UserInterfaceSizeClass?
    ) -> HomeFeedCardWidths? {
        guard horizontalSizeClass == .regular,
              verticalSizeClass == .regular,
              containerSize.width > 0 else { return nil }
        return openDuo(
            rowWidth: containerSize.width,
            isLandscape: containerSize.width >= wideExpandedMinimumWidth
        )
    }

    static func openDuo(rowWidth: CGFloat, isLandscape: Bool) -> HomeFeedCardWidths {
        let wide = isLandscape && rowWidth >= wideExpandedMinimumWidth
        let targetStill = wide ? expandedLandscapeStillWidth : expandedPortraitStillWidth
        let targetPoster = wide ? expandedLandscapePosterWidth : expandedPortraitPosterWidth
        let maxStill = max(
            minimumStillWidth,
            (rowWidth - 2 * HomeFeedMetrics.gutter - HomeFeedMetrics.cardSpacing).rounded(.down)
        )
        return HomeFeedCardWidths(
            still: min(targetStill, maxStill),
            poster: targetPoster
        )
    }
}

extension EnvironmentValues {
    /// Overrides Home's card widths; see `HomeFeedCardWidths`.
    @Entry var homeFeedCardWidths: HomeFeedCardWidths? = nil
}

// MARK: - Feed helpers

/// Row-shaping helpers shared by the Home feed.
enum HomeFeed {
    /// Resume rows get 16:9 stills rather than posters — showing where you
    /// are inside a runtime is the row's entire job.
    static func isResume(_ section: ResolvedSection) -> Bool {
        let type = section.sectionType.lowercased()
        return type == "continue_watching" || type == "in_progress"
    }
}

// MARK: - Metadata formatting

enum HomeFeedMeta {
    static func remaining(position: Double?, duration: Double?, locale: Locale) -> String? {
        guard let position, let duration, duration > 0, position > 0 else { return nil }
        let minutesLeft = Int((duration - position) / 60)
        guard minutesLeft > 0 else { return nil }
        return MediaTextFormatting.runtime(minutes: minutesLeft).map {
            AppLanguage.string(.homeTimeLeft($0), locale: locale)
        }
    }

    static func progress(for item: SectionItem) -> Double? {
        guard let position = item.positionSeconds,
              let duration = item.durationSeconds,
              duration > 0, position > 0 else { return nil }
        return min(max(position / duration, 0), 1)
    }

    /// Secondary caption line under a card title: "S01E02 · Pilot" for
    /// episodes, the time left or length of a book, otherwise the year, or
    /// the years a series ran. One line, so every card in a row keeps the
    /// same height.
    static func cardSecondLine(for item: SectionItem, locale: Locale) -> String? {
        EpisodeCardCaption.line(for: item, locale: locale)
            ?? BookCardCaption.line(for: item, locale: locale)
            ?? CardYears.caption(for: item, locale: locale)
    }

    /// Caption under a resume still — "23m left".
    ///
    /// Some items carry a resume position but no duration, which left their
    /// card showing a progress bar and no caption while the card beside it had
    /// one — ragged, and it read like missing data. Percentage is a weaker
    /// answer than time remaining but it is still true, and it keeps every
    /// resume card the same height.
    static func resumeCaption(for item: SectionItem, locale: Locale) -> String? {
        let progressText: String?
        if let remainingText = remaining(
            position: item.positionSeconds, duration: item.durationSeconds, locale: locale
        ) {
            progressText = remainingText
        } else if let fraction = progress(for: item) {
            progressText = AppLanguage.string(
                .homePercentWatched(Int((fraction * 100).rounded())), locale: locale
            )
        } else {
            progressText = nil
        }

        return progressText
    }

    /// The title a card should be captioned with. Episodes caption with the
    /// series name — the bare episode title is frequently "TBA".
    static func cardTitle(for item: SectionItem) -> String {
        item.type.lowercased() == "episode" ? (item.seriesTitle ?? item.title) : item.title
    }

}

// MARK: - Feed card adapters

/// Maps shelf data to the same poster used by Browse and saved lists.
struct HomePosterCard: View {
    let item: SectionItem
    var width: CGFloat = HomeFeedMetrics.posterWidth
    var showsProgress = false
    var opensResumeContext = false
    var episodeAccessibilityLabel: String? = nil
    var onRemoveFromContinueWatching: (() -> Void)? = nil
    var onSetWatched: ((Bool) async -> Bool)? = nil
    var onTap: (() -> Void)? = nil
    var secondLineOverride: String? = nil

    @Environment(\.locale) private var locale

    private static var scale: CGFloat { UICustomizationPreferences.shared.cardPresentation.posterSize.scale }

    static func artworkSize(width: CGFloat) -> CGSize {
        MediaCard.artworkSize(cardWidthOverride: width / scale)
    }

    var body: some View {
        MediaCard(
            title: HomeFeedMeta.cardTitle(for: item),
            posterUrl: item.posterUrl ?? "",
            thumbhash: item.posterThumbhash,
            episodeWatchState: item.isEpisodeItem ? EpisodeWatchState(sectionItem: item) : nil,
            imageIsEpisodeStill: item.posterIsEpisodeStill,
            mediaType: item.type,
            subtitle: secondLineOverride ?? HomeFeedMeta.cardSecondLine(for: item, locale: locale),
            progress: showsProgress ? HomeFeedMeta.progress(for: item) : nil,
            userState: item.userState,
            overlayData: OverlayData.from(item),
            action: { onTap?() },
            contentId: item.contentId,
            collectionTargetTitle: item.seriesTitle,
            detailSeedSource: .section(item),
            onRemoveFromContinueWatching: onRemoveFromContinueWatching,
            onSetWatched: onSetWatched,
            cardWidthOverride: width / Self.scale,
            episodeAccessibilityLabel: episodeAccessibilityLabel,
            usesProvidedTapAction: onTap != nil,
            opensContinueWatching: opensResumeContext
        )
    }
}

struct HomeStillCard: View {
    let item: SectionItem
    var width: CGFloat = HomeFeedMetrics.stillWidth
    var opensResumeContext = false
    var onRemoveFromContinueWatching: (() -> Void)? = nil
    var onSetWatched: ((Bool) async -> Bool)? = nil
    var onTap: (() -> Void)? = nil

    private static var scale: CGFloat { UICustomizationPreferences.shared.cardPresentation.posterSize.scale }

    static func artworkSize(width: CGFloat) -> CGSize {
        EpisodeThumbCard.artworkSize(baseWidth: width / scale)
    }

    var body: some View {
        EpisodeThumbCard(
            item: item,
            showProgress: true,
            action: { onTap?() },
            usesProvidedTapAction: onTap != nil,
            onRemoveFromContinueWatching: onRemoveFromContinueWatching,
            onSetWatched: onSetWatched,
            baseCardWidth: width / Self.scale,
            opensContinueWatching: opensResumeContext
        )
    }
}

// MARK: - Section header

/// Section header. Tighter and quieter than the shipping one: negative
/// tracking at this size stops the label sprawling.
struct HomeSectionHeader: View {
    let title: String
    var icon: String? = nil
    /// Makes the title a link with a chevron, as on web.
    var action: (() -> Void)? = nil
    /// Long-press quick customization actions for Variant 1 ("In-Place Direct").
    var onMoveToTop: (() -> Void)? = nil
    var onHideRow: (() -> Void)? = nil
    var onCustomizeHome: (() -> Void)? = nil

    private var hasContextActions: Bool {
        onMoveToTop != nil || onHideRow != nil || onCustomizeHome != nil
    }

    var body: some View {
        headerRow
            .modifier(SectionHeaderContextMenuModifier(
                isEnabled: hasContextActions,
                onMoveToTop: onMoveToTop,
                onHideRow: onHideRow,
                onCustomizeHome: onCustomizeHome
            ))
    }

    private var headerRow: some View {
        HStack(spacing: 7) {
            if let action {
                Button(action: action) {
                    HStack(spacing: 7) {
                        label
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color.siloOnSurface.opacity(0.5))
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text(SectionExploreAllCard.label))
            } else {
                label
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, HomeFeedMetrics.gutter)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var label: some View {
        if let icon {
            Image(systemName: icon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.siloOnSurface.opacity(0.85))
        }

        Text(title)
            .font(.siloHeadline)
            .tracking(-0.3)
            .foregroundStyle(Color.siloOnSurface)
            .lineLimit(1)
    }
}

private struct SectionHeaderContextMenuModifier: ViewModifier {
    let isEnabled: Bool
    let onMoveToTop: (() -> Void)?
    let onHideRow: (() -> Void)?
    let onCustomizeHome: (() -> Void)?

    func body(content: Content) -> some View {
        if isEnabled {
            content.contextMenu {
                if let onMoveToTop {
                    Button(action: onMoveToTop) {
                        Label(.homeCustomizeMoveToTop, systemImage: "arrow.up.to.line")
                    }
                }
                if let onHideRow {
                    Button(role: .destructive, action: onHideRow) {
                        Label(.homeCustomizeHideRow, systemImage: "eye.slash")
                    }
                }
                if let onCustomizeHome {
                    Divider()
                    Button(action: onCustomizeHome) {
                        Label(.homeCustomizeContextMenuAction, systemImage: "slider.horizontal.3")
                    }
                }
            }
        } else {
            content
        }
    }
}

// MARK: - Hero buttons
#endif
