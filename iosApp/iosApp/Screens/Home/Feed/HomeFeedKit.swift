#if !os(tvOS)
import SwiftUI

// MARK: - Metrics

/// Layout constants shared by the Design Lab variants.
///
/// These deliberately diverge from `SiloTheme` in a few places — the
/// divergences *are* the proposal, and each one is called out below so the
/// reasoning survives the experiment.
enum HomeFeedMetrics {
    /// True 2:3, the ratio every poster source (TMDB, TVDB, Fanart) ships.
    static let posterAspect: CGFloat = 3.0 / 2.0

    /// The app-wide poster width, so Home's rows match every other page.
    static let posterWidth: CGFloat = SiloTheme.posterCardWidth
    /// 16:9 still used by resume rows. Continue Watching is the row people
    /// act on most, so it reads as "one card plus a peek" rather than matching
    /// the poster rows' density — at 184 the stills felt like thumbnails and
    /// the progress rail was hard to read. Android's backdrop card is 280dp.
    /// Scaled by the Poster Size setting at the call site.
    #if os(macOS)
    static let stillWidth: CGFloat = 340
    #else
    static let stillWidth: CGFloat = 256
    #endif
    /// Runway under the last row so captions clear the floating tab bar.
    static let bottomRunway: CGFloat = 96

    static let posterRadius: CGFloat = 10
    static let stillRadius: CGFloat = 12

    /// Screen gutter. Matches `SiloTheme.safePadding` so variants stay
    /// aligned with the rest of the app's chrome.
    static let gutter: CGFloat = 16
    static let cardSpacing: CGFloat = 10
    /// Row-to-row gap. Slightly wider than today's 24 because the rows
    /// themselves are now tighter internally.
    static let sectionSpacing: CGFloat = 30
    /// Header baseline to the top of the artwork.
    static let headerGap: CGFloat = 12

    /// Card caption fonts. The Mac uses the shared card tokens, which are a
    /// step larger to suit its bigger cards.
    static var captionTitleFont: Font {
        #if os(macOS)
        .siloCardTitle
        #else
        .footnote.weight(.semibold)
        #endif
    }

    static var captionMetadataFont: Font {
        #if os(macOS)
        .siloCardMetadata
        #else
        .caption2
        #endif
    }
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
    /// episodes, otherwise the year, or the years a series ran. One line, so
    /// every card in a row keeps the same height.
    static func cardSecondLine(for item: SectionItem, locale: Locale) -> String? {
        EpisodeCardCaption.line(for: item, locale: locale) ?? CardYears.caption(for: item, locale: locale)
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

// MARK: - Navigation

/// Shared tap handling so every variant card opens detail the same way.
private struct HomeCardTap<Label: View>: View {
    let contentId: String
    let accessibilityLabel: String
    var continueWatchingItem: SectionItem? = nil
    /// The card's item, offered to the page a tap opens to draw from until
    /// its own detail loads.
    var seedItem: SectionItem? = nil
    /// Secondary action surfaced to VoiceOver. The card collapses its
    /// children into one element, so a nested play button would otherwise
    /// vanish from the accessibility tree.
    var accessibilityPlayAction: (name: LocalizedStringResource, perform: () -> Void)? = nil
    /// Replaces opening detail, for hosts that pick rather than browse.
    var onTap: (() -> Void)? = nil
    @ViewBuilder var label: () -> Label

    @Environment(AppRouter.self) private var router
    @Environment(\.browseLibraryId) private var browseLibraryId
    @State private var zoomSourceID = UUID()

    var body: some View {
        Button {
            if let onTap { onTap(); return }
            if let continueWatchingItem {
                router.presentContinueWatchingDetail(
                    for: continueWatchingItem,
                    libraryId: browseLibraryId,
                    zoomSourceID: zoomSourceID
                )
            } else {
                DetailSeedStore.offer(seedItem.map(DetailSeedSource.section), opening: contentId)
                router.presentItemDetail(
                    contentId: contentId,
                    libraryId: browseLibraryId,
                    zoomSourceID: zoomSourceID
                )
            }
        } label: {
            label().detailZoomSource(zoomSourceID)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .modifier(OptionalAccessibilityAction(action: accessibilityPlayAction))
    }
}

private struct OptionalAccessibilityAction: ViewModifier {
    let action: (name: LocalizedStringResource, perform: () -> Void)?

    func body(content: Content) -> some View {
        if let action {
            content.accessibilityAction(named: Text(action.name), action.perform)
        } else {
            content
        }
    }
}

// MARK: - Card context menu

/// Long-press menu for a Home card.
///
/// `MediaCard` carries these actions on Browse and For You, so a card that
/// loses them on Home behaves differently depending on which tab you found it
/// in — and `HomeViewModel`'s dismiss/watched mutations become unreachable.
/// Same action set and ordering as `MediaCard`: watched toggle, personal
/// lists, then the destructive removal.
private struct HomeCardMenu: ViewModifier {
    let item: SectionItem
    let onRemoveFromContinueWatching: (() -> Void)?
    let onSetWatched: ((Bool) async -> Bool)?

    /// Owned by the card, not the menu, so the artwork's watched check flips
    /// with the menu label instead of waiting on the Home refresh —
    /// `MediaCard` drives its badge from the same effective state.
    let personalState: MediaCardPersonalState
    @State private var isShowingAddToCollection = false

    private var isPlayed: Bool { personalState.isPlayed(item.userState) }
    private var isFavorite: Bool { personalState.isFavorite(item.userState) }
    private var inWatchlist: Bool { personalState.inWatchlist(item.userState) }

    /// Only cards backed by server user state get the personal-list entries,
    /// matching `MediaCard`.
    private var hasPersonalActions: Bool { item.userState != nil }

    /// Personal collections hold movies and series, not individual episodes;
    /// map episode cards (Continue Watching / Next Up) to their parent series ID.
    private var addToCollectionTargetId: String? {
        guard hasPersonalActions else { return nil }
        if SiloMediaType.isEpisode(item.type) {
            return item.seriesId
        }
        return item.contentId
    }

    private var hasAnyAction: Bool {
        hasPersonalActions || onSetWatched != nil || onRemoveFromContinueWatching != nil
    }

    func body(content: Content) -> some View {
        if hasAnyAction {
            content
                .contextMenu { menuItems }
                .mediaActionFeedback(personalState.feedback)
                .onChange(of: item.userState) { _, _ in
                    personalState.reset()
                }
                .sheet(isPresented: $isShowingAddToCollection) {
                    if let targetId = addToCollectionTargetId {
                        IOSAddToCollectionSheet(
                            contentId: targetId,
                            itemTitle: SiloMediaType.isEpisode(item.type) ? item.seriesTitle : item.title
                        )
                    }
                }
        } else {
            content
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        MediaStateMenuItems(
            isWatched: isPlayed,
            isFavorite: isFavorite,
            inWatchlist: inWatchlist,
            isNotInterested: personalState.isNotInterested(item.userState),
            isUpdating: personalState.feedback.isUpdating,
            onToggleWatched: canSetWatched ? toggleWatched : nil,
            onToggleFavorite: hasPersonalActions ? toggleFavorite : nil,
            onToggleWatchlist: hasPersonalActions ? toggleWatchlist : nil,
            onToggleNotInterested: MediaCardPersonalState.offersNotInterested(type: item.type, item.userState)
                ? toggleNotInterested : nil,
            onAddToCollection: addToCollectionTargetId != nil ? { isShowingAddToCollection = true } : nil
        )

        if let onRemoveFromContinueWatching {
            Button(role: .destructive, action: onRemoveFromContinueWatching) {
                Label(HomeDismissal.menuTitle(for: item), systemImage: "xmark.circle")
            }
        }
    }

    private var canSetWatched: Bool {
        onSetWatched != nil || (hasPersonalActions && !item.isAudiobook)
    }

    private func toggleWatched() {
        let write: MediaCardPersonalState.WatchedWrite = onSetWatched.map { .host($0) }
            ?? .catalog(contentId: item.contentId, seriesId: item.seriesId)
        personalState.toggleWatched(from: item.userState, via: write)
    }

    private func toggleFavorite() {
        personalState.toggleFavorite(contentId: item.contentId, from: item.userState)
    }

    private func toggleWatchlist() {
        personalState.toggleWatchlist(contentId: item.contentId, from: item.userState)
    }

    private func toggleNotInterested() {
        personalState.toggleNotInterested(contentId: item.contentId, from: item.userState)
    }
}

// MARK: - Watched check

/// Top-trailing watched indicator on the Home still card. The poster card
/// draws `CardWatchStatus` instead. Sized with the card's overlay badges.
private struct HomeWatchedCheck: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let scale = OverlayScale.wide(
            posterSize: UICustomizationPreferences.shared.cardPresentation.posterSize,
            dynamicTypeSize: dynamicTypeSize
        )
        Image(systemName: "checkmark")
            .font(.system(size: 9 * scale, weight: .bold))
            .foregroundStyle(Color.siloBackground)
            .frame(width: 18 * scale, height: 18 * scale)
            .background(Circle().fill(Color.siloOnSurface))
    }
}

// MARK: - Poster card

/// Poster card with the shipping card's flaws corrected: true 2:3 artwork,
/// a single-line title and the year folded onto the caption line instead of
/// occupying its own. Card overlays remain shared with the rest of the app.
struct HomePosterCard: View {
    let item: SectionItem
    var width: CGFloat = HomeFeedMetrics.posterWidth
    /// Draws the resume rail across the bottom of the artwork.
    var showsProgress: Bool = false
    var opensResumeContext = false

    /// The progress the card draws a bar for, if any.
    private var barProgress: Double? {
        showsProgress ? HomeFeedMeta.progress(for: item) : nil
    }
    /// Audiobook covers are square; stretching one into a 2:3 poster crops
    /// its edges off.
    var aspect: MediaCardAspect = .poster
    /// Episode context retained for accessibility. Episode numbers are
    /// intentionally not drawn over poster artwork.
    var episodeAccessibilityLabel: String? = nil
    /// Long-press actions, matching what `MediaCard` offers elsewhere.
    var onRemoveFromContinueWatching: (() -> Void)? = nil
    var onSetWatched: ((Bool) async -> Bool)? = nil
    /// Replaces opening detail; see `HomeCardTap.onTap`.
    var onTap: (() -> Void)? = nil
    /// Replaces the year/metadata caption line.
    var secondLineOverride: String? = nil

    @EnvironmentObject private var overlayStore: OverlayPrefsStore
    @Environment(\.locale) private var locale
    /// Optimistic personal state, shared with the menu so the badge flips the
    /// moment "Mark as Watched" is tapped rather than after the Home refresh.
    @State private var personalState = MediaCardPersonalState()

    private var isPlayed: Bool { personalState.isPlayed(item.userState) }

    private var height: CGFloat { Self.artworkSize(width: width, aspect: aspect).height }

    /// The size a poster card of `width` draws its artwork at.
    static func artworkSize(width: CGFloat, aspect: MediaCardAspect) -> CGSize {
        switch aspect {
        case .poster: CGSize(width: width, height: (width * HomeFeedMetrics.posterAspect).rounded())
        case .square: CGSize(width: width, height: width)
        }
    }

    var body: some View {
        HomeCardTap(
            contentId: item.contentId,
            accessibilityLabel: accessibilityDescription,
            continueWatchingItem: opensResumeContext ? item : nil,
            seedItem: item,
            onTap: onTap
        ) {
            VStack(alignment: .leading, spacing: 7) {
                artwork
                caption
            }
            .frame(width: width, alignment: .leading)
        }
        .modifier(HomeCardMenu(
            item: item,
            onRemoveFromContinueWatching: onRemoveFromContinueWatching,
            onSetWatched: onSetWatched,
            personalState: personalState
        ))
    }

    private var artwork: some View {
        AsyncImageView(
            url: item.posterUrl ?? "",
            thumbhash: item.posterThumbhash,
            targetSize: CGSize(width: width, height: height),
            contentMode: .fill,
            placeholderStyle: .artwork,
            placeholderSymbol: ArtworkPlaceholderSymbol.forMediaType(item.type)
        )
        .frame(width: width, height: height)
        .episodeSpoilerBlur(item.isEpisodeItem && EpisodeSpoilerPreferences.shared.settings.hidesImage(
            for: EpisodeWatchState(sectionItem: item, playedOverride: isPlayed), isEpisodeStill: item.posterIsEpisodeStill
        ))
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: HomeFeedMetrics.posterRadius, style: .continuous))
        // A hairline lifts the poster off a pure-black background. Without
        // it, dark artwork bleeds into the page and the card loses its edge.
        .overlay(
            RoundedRectangle(cornerRadius: HomeFeedMetrics.posterRadius, style: .continuous)
                .stroke(.white.opacity(0.08), lineWidth: 0.5)
        )
        .overlay {
            // Home uses the same renderer and resolved profile preferences as
            // Browse, For You, Watchlist, and Favorites. Keep this below the
            // progress rail and the watch status, which owns the top-right
            // corner.
            if overlayStore.enabled {
                CardOverlays(
                    data: OverlayData.from(item),
                    prefs: overlayStore.prefs,
                    variant: .poster,
                    images: overlayStore.images,
                    hasProgressBar: barProgress != nil
                )
                .frame(width: width, height: height)
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: HomeFeedMetrics.posterRadius,
                        style: .continuous
                    )
                )
            }
        }
        .overlay {
            // Shown whether or not badges are on.
            CardWatchStatus(
                played: isPlayed,
                episodesLeft: personalState.episodesLeft(item.userState),
                cardWidth: width
            )
        }
        .overlay(alignment: .bottom) {
            if let progress = barProgress {
                ProgressBar(value: progress)
            }
        }
        .overlay {
            DownloadedBadgeOverlay(contentId: item.contentId, padding: 6, clearsProgressBar: barProgress != nil)
        }
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(HomeFeedMeta.cardTitle(for: item))
                .font(HomeFeedMetrics.captionTitleFont)
                .foregroundStyle(Color.siloOnSurface)
                // One line, always. Reserving two lines (as the shipping card
                // does) makes every row 17pt taller than it needs to be; letting
                // it wrap makes row baselines ragged. Truncation is the honest
                // answer — the poster already carries the identity.
                .lineLimit(1)
                .truncationMode(.tail)

            if let secondLine = secondLineOverride ?? HomeFeedMeta.cardSecondLine(for: item, locale: locale) {
                Text(secondLine)
                    .font(HomeFeedMetrics.captionMetadataFont)
                    .foregroundStyle(Color.siloOnSurface.opacity(0.5))
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .frame(width: width, alignment: .leading)
    }

    private var accessibilityDescription: String {
        var components = [HomeFeedMeta.cardTitle(for: item)]
        if let episodeAccessibilityLabel {
            components.append(episodeAccessibilityLabel)
        } else if let years = CardYears.caption(for: item, locale: locale) {
            components.append(years)
        }
        if isPlayed {
            components.append(AppLanguage.string(.homeWatched, locale: locale))
        }
        return components.joined(separator: ", ")
    }
}

// MARK: - Still card (16:9)

/// Wide 16:9 card for resume rows. A half-watched episode is a *moment* in
/// a video, not a poster — the still plus an inline progress rail says
/// "you're 40 minutes into this" at a glance, which a 2:3 poster cannot.
struct HomeStillCard: View {
    let item: SectionItem
    var width: CGFloat = HomeFeedMetrics.stillWidth
    var opensResumeContext = false
    var onRemoveFromContinueWatching: (() -> Void)? = nil
    var onSetWatched: ((Bool) async -> Bool)? = nil
    /// Replaces opening detail and drops the direct-play action; see `HomeCardTap.onTap`.
    var onTap: (() -> Void)? = nil

    /// Optimistic personal state, shared with the menu — see `HomePosterCard`.
    @State private var personalState = MediaCardPersonalState()
    @EnvironmentObject private var overlayStore: OverlayPrefsStore
    @Environment(\.browseLibraryId) private var playbackLibraryId
    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    private var isPlayed: Bool { personalState.isPlayed(item.userState) }

    private var height: CGFloat { Self.artworkSize(width: width).height }

    /// The size a still card of `width` draws its artwork at.
    static func artworkSize(width: CGFloat) -> CGSize {
        CGSize(width: width, height: (width * 9.0 / 16.0).rounded())
    }

    /// Backdrop when the payload actually has one — some send `""` rather
    /// than omitting the field — otherwise the poster, with the thumbhash
    /// kept in lockstep so the blur placeholder previews the image that
    /// will actually load.
    static func art(for item: SectionItem) -> (url: String, thumbhash: String?) {
        if let backdrop = item.backdropUrl, !backdrop.isEmpty {
            return (backdrop, item.backdropThumbhash)
        }
        return (item.posterUrl ?? "", item.posterThumbhash)
    }

    /// Protect the selected episode still while preserving fallback artwork.
    private var hidesStill: Bool {
        return EpisodeSpoilerPreferences.shared.settings.hidesImage(for: item, playedOverride: isPlayed)
    }
    private var art: (url: String, thumbhash: String?) { Self.art(for: item) }

    var body: some View {
        HomeCardTap(
            contentId: item.contentId,
            accessibilityLabel: accessibilityDescription,
            continueWatchingItem: opensResumeContext ? item : nil,
            seedItem: item,
            accessibilityPlayAction: isDirectlyPlayable && onTap == nil
                ? (name: playActionName, perform: playItem)
                : nil,
            onTap: onTap
        ) {
            VStack(alignment: .leading, spacing: 8) {
                artwork
                caption
            }
            .frame(width: width, alignment: .leading)
        }
        .modifier(HomeCardMenu(
            item: item,
            onRemoveFromContinueWatching: onRemoveFromContinueWatching,
            onSetWatched: onSetWatched,
            personalState: personalState
        ))
    }

    private var artwork: some View {
        ZStack(alignment: .bottom) {
            AsyncImageView(
                url: art.url,
                thumbhash: art.thumbhash,
                targetSize: CGSize(width: width, height: height),
                contentMode: .fill,
                placeholderStyle: .artwork,
                // The play badge sits where the mark would.
                placeholderSymbol: onTap == nil ? nil : ArtworkPlaceholderSymbol.forMediaType(item.type)
            )
            .frame(width: width, height: height)
            .episodeSpoilerBlur(hidesStill)
            .clipped()

            // Scrim so the play affordance and rail stay legible over bright
            // stills without dimming the whole image.
            LinearGradient(
                colors: [.clear, .black.opacity(0.55)],
                startPoint: .center,
                endPoint: .bottom
            )
            .frame(height: height * 0.6)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .allowsHitTesting(false)

            if overlayStore.enabled {
                CardOverlays(
                    data: OverlayData.from(item),
                    prefs: overlayStore.prefs,
                    variant: .wide,
                    images: overlayStore.images
                )
                .frame(width: width, height: height)
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: HomeFeedMetrics.stillRadius,
                        style: .continuous
                    )
                )
            }

            if let progress = HomeFeedMeta.progress(for: item) {
                ProgressBar(value: progress)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: HomeFeedMetrics.stillRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: HomeFeedMetrics.stillRadius, style: .continuous)
                .stroke(.white.opacity(0.08), lineWidth: 0.5)
        )
        .overlay(alignment: .center) {
            // A host that picks on tap must not also offer direct playback.
            if onTap == nil { playBadge }
        }
        // A watched item can sit in Continue Watching again on a rewatch —
        // the check says "you've finished this before" alongside the rail's
        // "here's where you are now", same as the replaced EpisodeThumbCard.
        .overlay(alignment: .topTrailing) {
            if isPlayed {
                HomeWatchedCheck()
                    .padding(6)
            }
        }
        // Above the progress rail rather than on it — the rail owns the
        // bottom edge of a resume still.
        .overlay {
            DownloadedBadgeOverlay(contentId: item.contentId, padding: 6, clearsProgressBar: true)
        }
    }

    /// Quick-start affordance. Tapping the badge plays (or resumes) the item
    /// directly instead of opening its detail page; the rest of the still
    /// keeps the detail tap. Sized as a real touch target rather than a
    /// decorative glyph so a thumb lands on it reliably.
    @ViewBuilder
    private var playBadge: some View {
        let badge = Image(systemName: "play.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: 36, height: 36)
            .background(Circle().fill(.black.opacity(0.32)))
            .overlay(Circle().stroke(.white.opacity(0.38), lineWidth: 0.75))
            .contentShape(Circle())

        if isDirectlyPlayable {
            Button(action: playItem) { badge }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(playActionName))
        } else {
            badge.allowsHitTesting(false)
        }
    }

    private var isDirectlyPlayable: Bool { SiloMediaType.isDirectlyPlayable(item.type) }

    private var playActionName: LocalizedStringResource {
        (item.positionSeconds ?? 0) > 0 ? .cardMenuResume : .cardMenuPlay
    }

    private func playItem() {
        router.presentPlayer(
            contentId: item.contentId,
            libraryId: playbackLibraryId,
            resumePosition: item.positionSeconds,
            prefersLastUsedVersion: opensResumeContext,
            posterURL: item.posterUrl,
            backdropURL: item.backdropUrl
        )
    }

    /// Keep iOS resume cards the same height when only some items have a
    /// remaining-time caption, including as lazy cards enter/leave. iPad rails
    /// centre their cards, so a shorter card sits lower. macOS rails align to
    /// the top and need no placeholder line.
    private var reservesResumeCaption: Bool {
        #if os(iOS)
        opensResumeContext
        #else
        false
        #endif
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(HomeFeedMeta.cardTitle(for: item))
                .font(HomeFeedMetrics.captionTitleFont)
                .foregroundStyle(Color.siloOnSurface)
                .lineLimit(1)

            // Episode code + title (or the year for movies). Space is
            // reserved even when empty so a row mixing episodes and
            // movies keeps one caption height.
            Text(HomeFeedMeta.cardSecondLine(for: item, locale: locale) ?? "")
                .font(HomeFeedMetrics.captionMetadataFont)
                .foregroundStyle(Color.siloOnSurface.opacity(0.7))
                .monospacedDigit()
                .lineLimit(1, reservesSpace: true)
                .truncationMode(.tail)

            let resumeCaption = HomeFeedMeta.resumeCaption(for: item, locale: locale)
            if reservesResumeCaption || resumeCaption != nil {
                // The hidden placeholder only reserves the line's height.
                Text(resumeCaption ?? AppLanguage.string(.homeTimeLeft("0m"), locale: locale))
                    .font(HomeFeedMetrics.captionMetadataFont)
                    .foregroundStyle(Color.siloOnSurface.opacity(0.55))
                    .lineLimit(1)
                    .opacity(resumeCaption == nil ? 0 : 1)
                    .accessibilityHidden(resumeCaption == nil)
            }
        }
        .frame(width: width, alignment: .leading)
    }

    private var accessibilityDescription: String {
        var components = [HomeFeedMeta.cardTitle(for: item)]
        if let episodeLabel = EpisodeCardCaption.accessibilityLabel(for: item, locale: locale) {
            components.append(episodeLabel)
        } else if let years = CardYears.caption(for: item, locale: locale) {
            components.append(years)
        }
        if let resumeCaption = HomeFeedMeta.resumeCaption(for: item, locale: locale) {
            components.append(resumeCaption)
        }
        if isPlayed {
            components.append(AppLanguage.string(.homeWatched, locale: locale))
        }
        return components.joined(separator: ", ")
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
