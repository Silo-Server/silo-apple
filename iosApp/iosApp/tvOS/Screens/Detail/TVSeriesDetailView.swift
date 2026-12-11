#if os(tvOS)
import SwiftUI
import UIKit

/// Single-page Series experience. Episode focus updates the hero details and
/// selectors in place; Select quick-plays without pushing a second page.
/// The series overview lives permanently in the Details section below the fold.
struct TVSeriesDetailView: View {
    fileprivate enum PrimaryFocusRegion {
        case outside
        case mode
        case episodes
        case supporting
    }

    /// The page's focus bookkeeping, held by reference so the page body never
    /// depends on it. Only `isSelectingSeason` is observed, by the view that
    /// wraps the episode rail.
    @Observable
    fileprivate final class FocusRegionBox {
        @ObservationIgnored var value: PrimaryFocusRegion = .outside
        /// The season tab holding focus, as the season row last reported it.
        @ObservationIgnored var focusedModeId: String?
        @ObservationIgnored var modeActivationTask: Task<Void, Never>?
        var isSelectingSeason = false
    }

    private var primaryFocusRegion: PrimaryFocusRegion {
        get { focusRegion.value }
        nonmutating set {
            focusRegion.value = newValue
            let selectingSeason = newValue == .mode
            if focusRegion.isSelectingSeason != selectingSeason {
                focusRegion.isSelectingSeason = selectingSeason
            }
        }
    }

    let detail: ItemDetail
    /// The library the page shows the series in, if it was opened from one.
    var libraryId: Int? = nil
    let isFavorite: Bool
    let inWatchlist: Bool
    /// Whole-series state for More's series entry.
    let isSeriesWatched: Bool
    /// The selected season's state for More's season entry.
    let isSeasonWatched: Bool
    /// The collections holding the series; nil draws no row.
    var itemCollections: CatalogItemCollections? = nil
    let seasons: [Season]
    let selectedSeason: Season?
    /// The season the page opened on; a selection stranded outside every
    /// season list returns to it.
    let openingSeasonNumber: Int?
    let episodes: [EpisodeListItem]
    let episodeWindow: SeriesEpisodeWindow
    let carouselLoadFailed: Bool
    let onLoadMoreEpisodes: () -> Void
    let activeEpisodeContentId: String?
    /// Non-zero changes move the episode row to `activeEpisodeContentId`,
    /// even while the row holds focus.
    var episodeSelectionRequest = 0
    let episodeFavoriteStates: [String: Bool]
    let episodeWatchlistStates: [String: Bool]
    let isLoadingEpisodes: Bool
    let hierarchyError: String?
    let onRetryHierarchy: () async -> Void
    let selectedNextUpFileId: Int?
    /// The edition picked for the selected episode on this visit.
    let selectedNextUpEditionId: String?
    let selectedNextUpAudioTrackIndex: Int?
    let selectedNextUpSubtitleTrackIndex: Int?
    let nextUpPlaybackDetail: ItemDetail?
    /// The next-up episode's catalog item, kept when its playback details
    /// fail to load so the hero can still show the episode's ratings.
    let nextUpCatalogDetail: ItemDetail?
    var nextUpSubtitleOverrideCleared = false
    let trailerEntries: [TrailerRailEntry]
    let onSelectTrailer: (TrailerRailEntry) -> Void
    let onSelectSeason: (Season) async -> String?
    let onSetSeasonWatched: (Season, Bool) async -> PersonalStateOutcome
    /// `nil` restores the show overview and its suggested next episode.
    let onActivateEpisode: (_ contentId: String?) -> Void
    /// A card of another loaded season took focus (a gap card, or the
    /// active episode again after one): select that season without
    /// activating an episode.
    var onSelectLoadedSeason: ((_ seasonNumber: Int) -> Void)? = nil
    let onPlayEpisode: (_ contentId: String, _ fileId: Int?, _ startFromBeginning: Bool) -> Void
    let onSetEpisodeWatched: (_ contentId: String, _ played: Bool) async -> PersonalStateOutcome
    let onSetEpisodeFavorite: (_ contentId: String, _ isFavorite: Bool) async -> PersonalStateOutcome
    let onSetEpisodeWatchlist: (_ contentId: String, _ inWatchlist: Bool) async -> PersonalStateOutcome
    let onSelectNextUpVersion: (Int?) -> Void
    let onSelectNextUpEdition: (String) -> Void
    let onSelectNextUpAudioTrack: (Int?) -> Void
    let onSelectNextUpSubtitleTrack: (Int?) -> Void
    let onToggleFavorite: () -> Void
    let onToggleWatchlist: () -> Void
    let onToggleSeriesWatched: () async -> Void
    /// Nil hides Not interested: the server predates it.
    var isNotInterested: Bool? = nil
    var onToggleNotInterested: (() -> Void)? = nil
    let onPersonTap: (String) -> Void
    let onNavigateToItem: (String) -> Void
    /// On-view translation status of the series overview, drawn inside the
    /// synopsis while the show overview is on screen.
    var synopsisStatus: DescriptionTranslationStatus? = nil
    /// True while the selected season's episode descriptions are translating.
    var isTranslatingEpisodes = false
    /// Translate Description in the More menu; nil hides it. A More-menu
    /// item keeps the action reachable without adding a focus stop to the
    /// hero, whose synopsis is deliberately not focusable.
    var onTranslateDescription: (() -> Void)? = nil
    /// The viewer's rating of the series (never of an episode), 1...10, nil
    /// when unrated.
    var userRating: Int? = nil
    /// False on the card's provisional copy of the page: the star button is
    /// shown but takes no input yet.
    var canRate = false
    /// Nil removes the rating. Nil hides the star button.
    var onSetRating: ((Int?) -> Void)? = nil

    @Namespace private var detailFocusNamespace
    /// The hero's episode tab of a multi-episode video; see `heroParts`.
    @State private var selectedHeroPartId: String?
    @State private var userNavigated = false
    /// Upcoming and missing episodes for the seasons visited.
    @State private var episodeGaps = EpisodeGapsStore()
    /// The gap card (upcoming, missing, stack, or Fold) focused in the rail
    /// last; the hero describes it until a real episode takes focus.
    @State private var focusedGapId: String?
    /// The rail's gap cards by id, as of its last merge, for the hero.
    @State private var gapEntries: [String: EpisodeGapEntry] = [:]
    @State private var hierarchyRetryTask: Task<Void, Never>?
    @State private var isUpdatingWatched = false
    @State private var watchedUpdateFailed = false
    @State private var watchedNotice: PersonalStateNotice?
    /// Focus moves between the season row, the episodes and Cast write here
    /// rather than to page state: a whole-page rebuild on each of those moves
    /// stalled the main thread and dropped frames from the page scroll on
    /// older Apple TVs.
    @State private var focusRegion = FocusRegionBox()
    @State private var supportingRailFocusRequest = 0
    @State private var supportingRailFocusGeneration = 0
    /// The rail that led the supporting sections when the last handoff was
    /// requested. Only it receives `supportingRailFocusRequest`, so a rail
    /// that starts or stops leading later (the collections row loading or
    /// going away) never takes focus on its own.
    @State private var supportingRailHandoffTarget: SupportingRail?
    @State private var seasonSelection = SeriesSeasonSelection()
    @State private var episodeScrollTarget: String?
    /// The season row tab a rail marker hands focus to, with a count that
    /// repeats the same request.
    @State private var seasonRowFocusRequest: TVSeriesSeasonRow.FocusRequest?
    @State private var episodeScrollRequest = 0
    @State private var pageScroller = TVDetailPageScroller()
    @State private var uiCustomization = UICustomizationPreferences.shared
    @State private var shuffleLauncher = ShuffleLauncher()
    /// True while the star button edits; the season row, episodes and the
    /// rest of the page are disabled meanwhile.
    @State private var isRatingEditing = false
    @State private var collectionsModel: AddToCollectionModel?
    @ObservedObject private var profilePrefsStore = ProfilePrefsStore.shared
    @Environment(\.locale) private var locale

    private let noSeasonModeId = "series-season-none"
    /// The first supporting section, which the page centers.
    private let supportingAnchorId = "series-supporting"

    var body: some View {
        TVDetailPageSurface(backdropURL: detail.backdropUrl) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    heroView

                    VStack(alignment: .leading, spacing: TVDetailLayout.bodySectionSpacing) {
                        episodeExperience
                        if let cast = detail.cast, !cast.isEmpty {
                            castSection(cast: cast)
                        }
                        collectionsSection
                        trailersSection
                        similarSection
                        detailsSection
                    }
                    .padding(.horizontal, TVDetailLayout.horizontalInset)
                    .padding(.bottom, TVDetailLayout.pageBottomPadding)
                    .disabled(isRatingEditing)
                }
                .tvDetailPageScroller(pageScroller)
            }
            .ignoresSafeArea()
            .focusScope(detailFocusNamespace)
            .onChange(of: detail.contentId) { _, _ in
                collectionsModel = nil
            }
            // Another episode's video opens on its first episode's tab.
            .onChange(of: displayedEpisode?.contentId) { _, _ in
                selectedHeroPartId = nil
            }
            .alert(
                Text(.homeUpdateFailedTitle),
                isPresented: Binding(
                    get: { collectionsModel?.errorMessage != nil && collectionsModel?.hasMutationError == true },
                    set: { if !$0 { collectionsModel?.clearError() } }
                )
            ) {
                Button(.homeUpdateFailedOk, role: .cancel) {}
            } message: {
                if let error = collectionsModel?.errorMessage {
                    Text(verbatim: error)
                }
            }
            .tvActionPopoverHost()
        }
        // A handoff belongs to the rail that led when it was asked for; once
        // another rail leads, it is dropped rather than delivered late.
        .onChange(of: leadingSupportingRail) { _, leader in
            if supportingRailHandoffTarget != leader { supportingRailHandoffTarget = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { notification in
            // Nothing resets this flag, so stop walking the hierarchy once set.
            guard !userNavigated else { return }
            // Automatic fallback has no heading. Observe native movement; do
            // not intercept remote presses or infer intent from focus alone.
            guard let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey]
                    as? UIFocusUpdateContext,
                  let scrollView = pageScroller.scrollView else { return }
            let previouslyInPage = context.previouslyFocusedView?.isDescendant(of: scrollView) == true
            let nextInPage = context.nextFocusedView?.isDescendant(of: scrollView) == true
            let directionalMove = !context.focusHeading.isEmpty && (previouslyInPage || nextInPage)
            // Selecting an automatically focused control can open a modal
            // without any directional movement. That interaction also wins.
            let leftPage = previouslyInPage && context.nextFocusedView != nil && !nextInPage
            guard directionalMove || leftPage else { return }
            userNavigated = true
        }
        .onDisappear {
            userNavigated = true
            hierarchyRetryTask?.cancel()
            hierarchyRetryTask = nil
            focusRegion.modeActivationTask?.cancel()
            focusRegion.modeActivationTask = nil
            seasonSelection.cancel()
            pageScroller.detach()
        }
        .alert(Text(.detailWatchedErrorTitle), isPresented: $watchedUpdateFailed) {
            Button(role: .cancel) {} label: { Text(.detailWatchedErrorOk) }
        } message: {
            Text(.detailWatchedErrorBody)
        }
        .personalStateNoticeAlert($watchedNotice)
        .shuffleFailureAlert(shuffleLauncher)
    }

    // MARK: - Fixed series hero

    private var heroView: some View {
        TVDetailHero(
            // Show and Season browsing share one title identity. Episode
            // focus changes the bounded synopsis/metadata only, never the
            // logo or title block that determines the page geometry.
            title: detail.title,
            logoUrl: detail.logoUrl,
            // Deliberately never switch to a real episode's artwork. The
            // series image remains a stable visual anchor while episode
            // details change. A gap card has no page of its own, so the
            // header shows the card's art instead.
            backdropUrl: heroBackdrop.url,
            backdropThumbhash: heroBackdrop.thumbhash,
            eyebrow: nil,
            sourceTokens: heroSourceTokens,
            ratingChip: TVHeroMetadata.contentRatingChip(from: detail),
            overlayData: OverlayData.from(detail),
            overview: heroOverview,
            synopsisStatus: heroSynopsisStatus,
            factsLine: heroFactsLine,
            ratings: heroRatings,
            // The series' rating, also while an episode's facts are shown.
            personalRating: TVHeroPersonalRating(score: userRating, isSeries: true),
            // Series cast is intentionally painted once across Show, Season,
            // and episode focus. Episode credits are almost always identical;
            // retaining this value avoids a blank/load/change flash in the
            // bottom-locked disclosure block.
            starringText: TVHeroMetadata.starringText(from: detail, locale: locale),
            playbackSummary: TVPlaybackSelectionSummary.make(
                currentVersion: effectiveNextUpVersion,
                selectedVersionFileId: selectedNextUpFileId,
                selectedAudioTrackIndex: selectedNextUpAudioTrackIndex,
                selectedSubtitleTrackIndex: selectedNextUpSubtitleTrackIndex,
                subtitleMode: nextUpSubtitleOverrideCleared
                    ? nil
                    : matchingPlaybackDetail?.effectiveSubtitleMode,
                subtitleSignature: nextUpSubtitleOverrideCleared
                    ? nil
                    : matchingPlaybackDetail?.effectiveSubtitleTrackSignature,
                preferredSubtitleLanguage: profilePrefsStore.preferredSubtitleLanguage,
                showForcedSubtitles: matchingPlaybackDetail?.showsForcedSubtitles ?? true,
                locale: locale
            ),
            showsPlaybackSummary: heroGap == nil && (isLoadingEpisodes || playbackEpisode != nil),
            backdropHeight: TVDetailLayout.heroHeight,
            // The hero shares the standard height and title inset with Movie
            // so the first viewport bottoms out on the episode rail: the season
            // row lands at ~690 and the rail finishes just above the bottom
            // safe area with Cast & Crew fully below the fold.
            heroHeight: TVDetailLayout.heroHeight - heroLift,
            topInset: TVDetailLayout.heroTopInset - heroLift,
            // Reserves the action controls plus the fixed three-line synopsis slot.
            editorialReservedHeight: 435,
            metadataReservedHeight: 36,
            // Fits three 26-point synopsis lines plus line spacing.
            synopsisReservedHeight: 112,
            // The rating editor must stay the only enabled control while it
            // edits; an enabled tab above it would take focus and cancel the draft.
            synopsisAccessory: heroPartTabs.map { AnyView($0.disabled(isRatingEditing)) },
            creditReservedHeight: 28,
            actionSpacing: 4,
            extendsBackdropFadeBelowHero: true,
            actions: {
                showActionRow
            },
            belowSynopsis: { EmptyView() }
        )
    }

    // MARK: - Multi-episode video

    /// The episodes a multi-episode video plays, when their descriptions
    /// differ: the hero then offers a tab per episode under the synopsis.
    private var heroParts: [EpisodePart]? {
        displayedEpisode?.tabbedParts
    }

    /// The episode tab chosen, the video's first episode by default.
    private var heroSelectedPart: EpisodePart? {
        displayedEpisode?.tabbedPart(selectedId: selectedHeroPartId)
    }

    /// "E4", "E5". Moving focus onto a tab selects it, so the synopsis
    /// follows focus like the episode row does; Up and Down reach the
    /// action row as usual.
    private var heroPartTabs: TVHeroEpisodePartTabs? {
        guard heroGap == nil, let parts = heroParts, let selected = heroSelectedPart else { return nil }
        return TVHeroEpisodePartTabs(
            parts: parts,
            selectedId: selected.contentId,
            // Focus can land on a tab without a remote move (the focus
            // engine's own choice), so selecting one does not count as the
            // user navigating; the page's directional-move observer records
            // real moves and keeps Play's initial focus intact otherwise.
            onSelect: { id in
                selectedHeroPartId = id
            },
            onFocusChange: { focused in
                if focused { pageScroller.scrollToTop() }
            }
        )
    }

    /// The episode text the hero shows. The season's episode rows are what
    /// an on-view translation refreshes, so they win over the focused
    /// episode's playback detail, which is read once per focus.
    ///
    /// Spoiler protection keeps the episode title and drops its description
    /// (the Series overview is never hidden). The playback detail may be a
    /// cached copy; the refreshed episode list can know the episode has
    /// started, so either source can reveal it.
    private var heroEpisodeOverview: (text: String, machineTranslatedFields: [String]?)? {
        let spoilers = EpisodeSpoilerPreferences.shared.settings
        let hidesOverview = [matchingPlaybackDetail?.userData, displayedEpisode?.userData]
            .allSatisfy { spoilers.hidesOverview(for: EpisodeWatchState($0)) }
        if hidesOverview { return nil }
        if let part = heroSelectedPart, part.contentId != displayedEpisode?.contentId {
            // A later episode's tab: its description arrives with the row.
            guard let overview = part.overview, !overview.isEmpty else { return nil }
            return (overview, part.machineTranslatedFields)
        }
        if let episode = displayedEpisode, let overview = episode.overview, !overview.isEmpty {
            return (overview, episode.machineTranslatedFields)
        }
        if let detail = matchingPlaybackDetail, let overview = detail.overview, !overview.isEmpty {
            return (overview, detail.machineTranslatedFields)
        }
        return nil
    }

    private var heroSynopsisStatus: DescriptionTranslationStatus? {
        if heroGap != nil { return nil }
        guard displayedEpisode != nil else { return synopsisStatus }
        guard let overview = heroEpisodeOverview else { return nil }
        // A pending translation is known for the row's own (first episode's)
        // description; a later episode's tab carries only its AI marker.
        let showsLaterPart = heroSelectedPart.map { $0.contentId != displayedEpisode?.contentId } ?? false
        return .resolve(
            translating: !showsLaterPart && isTranslatingEpisodes
                && displayedEpisode?.pendingTranslationLanguage?.isEmpty == false,
            machineTranslatedFields: overview.machineTranslatedFields
        )
    }

    private var heroOverview: String? {
        if let heroGap { return gapHeroOverview(heroGap) }
        guard displayedEpisode != nil else { return detail.overview }
        // A multi-episode video with tabs names the chosen tab's episode;
        // without tabs it shows its first episode's title, as a single
        // episode does, playback detail's title first. That detail describes
        // the first episode, so an untitled later tab reads "Episode 5".
        let partTitle = heroSelectedPart.map { $0.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        let laterPart = heroSelectedPart.flatMap { $0.contentId == displayedEpisode?.contentId ? nil : $0 }
        let episodeTitle = partTitle.flatMap { $0.isEmpty ? nil : $0 }
            ?? laterPart.map { AppLanguage.string(.detailEpisode(LocaleFormat.integer($0.episodeNumber, locale: locale)), locale: locale) }
            ?? matchingPlaybackDetail?.title
            ?? displayedEpisode?.title
            ?? displayedEpisode.map { AppLanguage.string(.detailEpisode(LocaleFormat.integer($0.episodeNumber, locale: locale)), locale: locale) }
        let overview = heroEpisodeOverview?.text
        switch (episodeTitle, overview) {
        case let (.some(title), .some(line)) where !title.isEmpty && !line.isEmpty:
            return "\(title) · \(line)"
        case let (.some(title), _):
            return title
        case let (_, .some(line)):
            return line
        default:
            return nil
        }
    }

    private var heroSourceTokens: [String] {
        if let heroGap { return gapHeroSourceTokens(heroGap) }
        guard let episode = displayedEpisode else {
            return TVHeroMetadata.seriesSourceTokens(from: detail)
        }
        // A date-labeled series (sports): the facts line below already shows
        // the air date, which replaces the synthetic season and episode.
        if EpisodeLabel.isNamedByDate(labels: detail.episodeLabels, airDate: episode.airDate) {
            return []
        }
        // A multi-episode video: "S1·E4–E5 · 2 episodes".
        if let count = episode.rangeCountText(locale: locale) {
            let code = EpisodeLabel.code(
                season: episode.seasonNumber, episode: episode.episodeNumber, end: episode.episodeNumberEnd,
                style: .dotted, locale: locale
            )
            return [code, count]
        }
        return [heroSeasonName(episode.seasonNumber), heroEpisodeName(episode.episodeNumber)]
    }

    /// "Season 4", or "Specials" for season 0.
    private func heroSeasonName(_ season: Int) -> String {
        AppLanguage.string(season == 0 ? .detailSpecials : .detailSeason(LocaleFormat.integer(season, locale: locale)), locale: locale)
    }

    /// "Episode 3".
    private func heroEpisodeName(_ episode: Int) -> String {
        AppLanguage.string(.detailEpisode(LocaleFormat.integer(episode, locale: locale)), locale: locale)
    }

    private var heroFactsLine: [TVHeroFactToken] {
        if let heroGap { return gapHeroFactsLine(heroGap) }
        guard let episode = displayedEpisode else {
            return TVHeroMetadata.seriesFactsLine(from: detail, seasons: seasons, locale: locale)
        }
        return TVHeroMetadata.seriesEpisodeFactsLine(
            episode: episode,
            playbackDetail: matchingPlaybackDetail,
            selectedVersion: effectiveNextUpVersion
        )
    }

    /// The show's ratings while episodes are loading or empty. With an episode
    /// active, the row follows the facts and shows that episode's own ratings
    /// once its detail has loaded; the fixed metadata slot keeps the layout
    /// still meanwhile. A fresh catalog detail is authoritative, even when its
    /// list is empty; the playback detail may be a cached copy kept only for
    /// its selectors.
    private var heroRatings: [DisplayRating] {
        if heroGap != nil { return [] }
        guard displayedEpisode != nil else {
            return detail.displayRatings
        }
        return (matchingCatalogDetail ?? matchingPlaybackDetail)?.displayRatings ?? []
    }

    // MARK: - Show mode actions

    private var showActionRow: some View {
        let gapAction = gapPrimaryAction
        return TVDetailActionRow(
            playTitle: gapAction?.title ?? playbackEpisode.map(showPlayTitle(for:)),
            playSubtitle: nil,
            onPlay: {
                userNavigated = true
                if heroGap != nil {
                    guard let gapAction, gapAction.button.isEnabled else { return }
                    if gapAction.button.isNotify {
                        Task { await episodeGaps.toggleFollow(gapAction.gap) }
                    } else {
                        Task { await episodeGaps.request(gapAction.gap) }
                    }
                    return
                }
                guard let episode = playbackEpisode else { return }
                onPlayEpisode(episode.contentId, selectedFileId(for: episode), false)
            },
            onStartOver: heroGap == nil && playbackEpisode?.userData?.isInProgress == true
                ? {
                    userNavigated = true
                    guard let episode = playbackEpisode else { return }
                    onPlayEpisode(episode.contentId, selectedFileId(for: episode), true)
                }
                : nil,
            inWatchlist: inWatchlist,
            onToggleWatchlist: {
                userNavigated = true
                onToggleWatchlist()
            },
            focusResetKey: detail.contentId,
            initialFocusScope: .page,
            focusNamespace: detailFocusNamespace,
            stabilizesFocusMotion: true,
            primaryButtonWidth: 340,
            // A missing season that can't be requested gets no main button;
            // the next button takes its place.
            // A season the library has none of has nothing to play: the
            // hero keeps Watchlist and More.
            showsPlayButton: (heroGap == nil && !selectsUnavailableSeason) || gapAction != nil,
            playIcon: gapAction?.icon ?? "play.fill",
            playGapRequest: gapAction.map {
                (episodeGaps.requestState(for: $0.gap), $0.gap.episode.seasonNumber)
            },
            isPlayDisabled: gapAction.map { !$0.button.keepsFocus } ?? false,
            handlesPlayPauseCommand: heroGap == nil && !selectsUnavailableSeason,
            isPlaybackLoading: isLoadingEpisodes && playbackEpisode == nil && !selectsUnavailableSeason,
            allowsInitialPlayFocus: !userNavigated,
            tracksInitialFocusNavigation: true,
            rating: ratingInput,
            isRatingEditing: $isRatingEditing,
            onFocusChange: { focused in
                // The action row sits above the season row; the page
                // returns to the top but stays scrollable there.
                if focused { pageScroller.scrollToTop() }
            },
            playbackSelectors: { focus in
                // Keep all three triggers mounted while a newly focused
                // episode's playback detail loads. They disable themselves
                // until a valid version arrives, preserving every x-position.
                TVPlaybackActionSelectors(
                    versions: nextUpVersions,
                    variants: matchingPlaybackDetail?.playbackVariants,
                    currentVersion: effectiveNextUpVersion,
                    selectedVersionFileId: selectedNextUpFileId,
                    selectedAudioTrackIndex: selectedNextUpAudioTrackIndex,
                    selectedSubtitleTrackIndex: selectedNextUpSubtitleTrackIndex,
                    subtitleMode: nextUpSubtitleOverrideCleared
                        ? nil
                        : matchingPlaybackDetail?.effectiveSubtitleMode,
                    subtitleSignature: nextUpSubtitleOverrideCleared
                        ? nil
                        : matchingPlaybackDetail?.effectiveSubtitleTrackSignature,
                    showForcedSubtitles: matchingPlaybackDetail?.showsForcedSubtitles ?? true,
                    preferredSubtitleLanguage: profilePrefsStore.preferredSubtitleLanguage,
                    onSelectVersion: onSelectNextUpVersion,
                    onSelectEdition: onSelectNextUpEdition,
                    onSelectAudioTrack: onSelectNextUpAudioTrack,
                    onSelectSubtitleTrack: onSelectNextUpSubtitleTrack,
                    focus: focus,
                    // A gap has no file to pick a version or track of.
                    isDisabled: heroGap != nil
                )
            },
            moreMenu: { moreMenu }
        )
    }

    // MARK: - Upcoming and missing episodes in the hero

    /// The focused gap card's entry, while it still exists in the rail.
    private var heroGap: EpisodeGapEntry? {
        focusedGapId.flatMap { gapEntries[$0] }
    }

    private func gapHeroOverview(_ entry: EpisodeGapEntry) -> String? {
        switch entry {
        case .gap(let gap):
            let episode = gap.episode
            let trimmed = episode.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = !trimmed.isEmpty
                ? trimmed
                : heroEpisodeName(episode.episodeNumber)
            // Spoiler protection keeps the title and drops the description;
            // a missing or upcoming episode is always unwatched.
            guard !EpisodeSpoilerPreferences.shared.gapCardSettings.hidesOverviews,
                  let overview = episode.overview, !overview.isEmpty else { return title }
            return "\(AppLanguage.isolated(title)) · \(overview)"
        case .stack(let stack), .fold(let stack):
            return "\(stack.countText(locale: locale)) · \(stack.airedText(locale: locale))"
        }
    }

    /// The series backdrop, or while a gap card has focus that card's art:
    /// its still, the season poster, the series poster, or nothing.
    private var heroBackdrop: (url: String?, thumbhash: String?) {
        guard let heroGap else { return (detail.backdropUrl, detail.backdropThumbhash) }
        switch heroGap.leadingGap.art {
        case .image(let url, let thumbhash): return (url, thumbhash)
        case .blank: return (nil, nil)
        }
    }

    /// "S04E03", or "Missing · Season 60 · S60E101–E200" for a run.
    private func gapHeroSourceTokens(_ entry: EpisodeGapEntry) -> [String] {
        let gap = entry.leadingGap
        let season = heroSeasonName(gap.episode.seasonNumber)
        switch entry {
        case .gap:
            return [EpisodeLabel.code(
                season: gap.episode.seasonNumber, episode: gap.episode.episodeNumber, end: nil, locale: locale
            )]
        case .stack(let stack), .fold(let stack):
            return [AppLanguage.string(gap.kind.tag, locale: locale), season, stack.rangeCode(locale: locale)]
        }
    }

    /// The air date and how far off it is, or the Missing tag.
    private func gapHeroFactsLine(_ entry: EpisodeGapEntry) -> [TVHeroFactToken] {
        guard case .gap(let gap) = entry else { return [] }
        var tokens: [TVHeroFactToken] = [.text(gap.dateText(locale: locale))]
        tokens.append(.text(gap.relativeText(locale: locale) ?? AppLanguage.string(gap.kind.tag, locale: locale)))
        return tokens
    }

    /// The main button while a gap card is focused: Request Season N (or its
    /// state) for missing episodes, Notify me / Notifying on someone else's
    /// request, the air date for an upcoming one. Nothing on a Fold card.
    private var gapPrimaryAction: (title: String, icon: String, button: EpisodeGapHeroButton, gap: EpisodeGap)? {
        guard let entry = heroGap,
              case let gap = entry.leadingGap,
              let button = EpisodeGapHeroButton(entry: entry, requestState: episodeGaps.requestState(for: gap))
        else { return nil }
        let notifyMe = AppLanguage.string(.detailMissingNotifyMe, locale: locale)
        let notifying = AppLanguage.string(.detailMissingNotifying, locale: locale)
        let ringing = "bell.and.waves.left.and.right.fill"
        let (title, icon): (String, String)
        switch button {
        case .airs:
            (title, icon) = (
                AppLanguage.string(.detailUpcomingAirsButton(gap.dateText(locale: locale)), locale: locale),
                "calendar"
            )
        case .request:
            (title, icon) = (
                AppLanguage.string(.detailMissingRequestSeason(gap.episode.seasonNumber), locale: locale),
                "plus"
            )
        case .requesting:
            // Still focusable (`keepsFocus`); a press does nothing until
            // the request settles.
            (title, icon) = (AppLanguage.string(.detailMissingRequesting, locale: locale), "hourglass")
        case .requested:
            (title, icon) = (AppLanguage.string(.detailMissingRequested, locale: locale), "checkmark")
        case .notifyMe:
            (title, icon) = (notifyMe, "bell")
        case .notifying:
            (title, icon) = (notifying, ringing)
        case .notifyPending(let following):
            // Still focusable (`keepsFocus`); a press does nothing until
            // the toggle settles.
            (title, icon) = (following ? notifying : notifyMe, "hourglass")
        }
        return (title, icon, button, gap)
    }

    private var ratingInput: TVDetailRating? {
        guard SiloMediaType.isSeries(detail.type), let onSetRating else { return nil }
        return TVDetailRating(
            score: userRating,
            isSeries: true,
            isWatched: isSeriesWatched,
            isAvailable: canRate,
            onChange: onSetRating
        )
    }

    private func showPlayTitle(for episode: EpisodeListItem) -> String {
        let season = LocaleFormat.codeNumber(episode.seasonNumber)
        let number = LocaleFormat.codeNumber(episode.episodeNumber)
        // A position saved on another edition than the one shown isn't
        // resumed: Play starts the shown one at 0.
        let shown = matchingPlaybackDetail?.contentId == episode.contentId ? effectiveNextUpVersion : nil
        let resumes = episode.userData?.isInProgress == true
            && DetailVersionSelection.savedPositionIsInEdition(
                of: shown, in: nextUpVersions, userData: episode.userData
            )
        // A date-labeled series (sports): "Play Nov 20, 2026"; a
        // multi-episode video: "Play S1·E4–E5".
        if episode.isMultiEpisode || EpisodeLabel.isNamedByDate(labels: detail.episodeLabels, airDate: episode.airDate) {
            let code = EpisodeLabel.text(
                season: episode.seasonNumber, episode: episode.episodeNumber, end: episode.episodeNumberEnd,
                style: .dotted, labels: detail.episodeLabels, airDate: episode.airDate, locale: locale
            )
            return AppLanguage.string(
                resumes ? .detailResumeEpisodeCode(code) : .detailPlayEpisodeCode(code),
                locale: locale
            )
        }
        return AppLanguage.string(
            resumes
                ? .detailResumeEpisode(season, number)
                : .detailPlayEpisode(season, number),
            locale: locale
        )
    }

    // MARK: - Show / Season modes and episode carousel

    private var episodeExperience: some View {
        let gapMerge = railGapMerge
        return VStack(alignment: .leading, spacing: 14) {
            if seasons.isEmpty {
                HStack(spacing: 12) {
                    ForEach(0..<4) { _ in
                        RoundedRectangle(cornerRadius: 10)
                            .fill(.white.opacity(0.10))
                            .frame(width: 170, height: 48)
                    }
                }
                .frame(height: 60)
                .opacity(isLoadingEpisodes ? 1 : 0)
                .accessibilityHidden(!isLoadingEpisodes)
                .accessibilityLabel(Text(.detailSeasonsLoading))
            } else {
                modeRow(gapMerge)
            }
            episodeBody(gapMerge)
            // A failed library refresh with the rail still showing: its
            // episodes, or a fileless season's gap cards (as on the phone).
            // A fileless season with no cards shows it in the rail's place.
            if let hierarchyError, !showsFilelessGapState(gapMerge),
               !episodeWindow.episodes.isEmpty || selectedFilelessSeason != nil {
                hierarchyErrorRow(hierarchyError)
                    .focusSection()
            }
            if carouselLoadFailed {
                Text(.detailEpisodesLoadMoreFailed)
                    .font(.system(size: 18))
                    .foregroundStyle(Color.siloSecondaryText)
            }
        }
        // Here rather than on the rail, which a loading, failed or empty
        // season replaces: the hero never keeps the previous season's card.
        .onChange(of: gapMerge.entries, initial: true) { _, entries in
            gapEntries = entries
        }
        .onChange(of: selectedSeason?.contentId) { _, _ in
            // A gap card that selected its own season keeps the header.
            guard let focusedGapId,
                  gapEntries[focusedGapId]?.leadingGap.episode.seasonNumber != selectedSeason?.seasonNumber
            else { return }
            self.focusedGapId = nil
        }
        .task(id: railGapSeasons) {
            // Every season with episodes in the rail, the selected one
            // first: the adjacent seasons' pages load ahead of focus,
            // so their gaps sit in place before the viewer reaches them.
            // A missing or upcoming season has only its gap cards to show.
            // A superseded window starts no further reads; the one under
            // way still finishes for a revisit.
            for season in railGapSeasons {
                if Task.isCancelled { return }
                await episodeGaps.load(season)
            }
        }
        .task(id: detail.contentId) {
            // The series' missing and upcoming seasons, for the season row.
            await episodeGaps.loadUnavailableSeasons(seriesId: detail.contentId, libraryId: libraryId)
        }
        .onChange(of: strandedSelectionFallback?.id, initial: true) { _, _ in
            // A selection no list holds (its season left the library, or
            // the settled list does not have it) returns to the season the
            // page opened on.
            guard let strandedSelectionFallback else { return }
            activateSeason(strandedSelectionFallback)
        }
    }

    private func modeRow(_ gapMerge: EpisodeGapMerge) -> some View {
        let entries = episodeGaps.seasonPicker(SeriesEpisodeWindow.orderedSeasons(seasons))
        return TVSeriesSeasonRow(
            tabs: entries.map(seasonTab),
            // A season inside a folded run shows (and takes focus) as the run.
            selectedId: EpisodeGapRules.selectedEntryId(in: entries, seasonId: selectedSeason?.id) ?? selectedModeId,
            selectedSeasonId: selectedSeason?.id,
            // A failed library refresh always shows a Retry below the
            // row (in the rail's place, or under it), which Down reaches.
            handsDownToSupporting: railIsEmpty(gapMerge) && hierarchyError == nil,
            onSelect: selectPickerEntry,
            onToggleWatched: { id in
                guard let season = seasons.first(where: { $0.id == id }) else { return }
                setSeasonWatched(season)
            },
            onMoveDownPastEmptyEpisodes: focusSupportingRail,
            onFocusChange: modeFocusChanged,
            focusRequest: seasonRowFocusRequest
        )
    }

    /// A season row tab for a picker entry. Missing and upcoming seasons,
    /// runs of missing seasons and their Fold entries carry their kind.
    private func seasonTab(_ entry: SeasonPickerEntry) -> TVSeriesSeasonRow.Tab {
        switch entry {
        case .season(let season):
            return TVSeriesSeasonRow.Tab(
                id: season.id,
                title: seasonLabel(season),
                isWatched: season.userData?.played == true,
                canSetWatched: !isUpdatingWatched && season.episodeCount != 0
            )
        case .unavailable, .run, .fold:
            guard let text = entry.gapPillText(locale: locale) else {
                preconditionFailure("A missing, upcoming, run or Fold entry always has pill text")
            }
            var focusAfterSelect: String?
            if case .fold(let run, atEnd: true) = entry {
                // The end Fold entry goes away with the run: focus returns
                // to the run's pill, which takes the first Fold entry's id.
                focusAfterSelect = run.id
            }
            return TVSeriesSeasonRow.Tab(
                id: entry.id, title: text.title, isWatched: false, canSetWatched: false,
                gapKind: SeasonGapPillKind(entry), accessibilityLabel: text.accessibilityLabel,
                date: text.date, focusAfterSelect: focusAfterSelect
            )
        }
    }

    /// Select on a rail marker: what its season row tab does, then focus
    /// moves up to that tab (an unfolded run's leading Fold tab), as on
    /// Android TV. Down from there comes back to the rail.
    private func openSeasonMarker(_ marker: SeasonGapMarker) {
        userNavigated = true
        let opening = episodeGaps.openSeasonMarker(marker)
        if opening.selectsSeason, let season = pickerSeason(opening.focusId) {
            activateSeason(season, explicitly: true)
        }
        seasonRowFocusRequest = TVSeriesSeasonRow.FocusRequest(
            id: opening.focusId, count: (seasonRowFocusRequest?.count ?? 0) + 1
        )
    }

    /// Select on a season row tab: selects its season, or unfolds (folds)
    /// its run.
    private func selectPickerEntry(_ id: String) {
        userNavigated = true
        if let season = pickerSeason(id) {
            activateSeason(season, explicitly: true)
        } else {
            episodeGaps.toggleSeasonRun(id)
        }
    }

    /// The season a season row tab selects: a library season, or a missing
    /// or upcoming one. Nil for a run's tab and its Fold entries.
    private func pickerSeason(_ id: String) -> Season? {
        if let season = seasons.first(where: { $0.id == id }) { return season }
        return episodeGaps.unavailableSeasons.first { $0.contentId == id }.map(Season.init(unavailable:))
    }

    /// The selected season when the library has none of it: the rail shows
    /// its episodes as gap cards alone.
    private var selectedFilelessSeason: Season? {
        selectsUnavailableSeason ? selectedSeason : nil
    }

    /// The selected season is not one of the library's: a missing or
    /// upcoming season, or one that left the library. It offers nothing to
    /// play.
    private var selectsUnavailableSeason: Bool {
        EpisodeGapRules.selectsUnavailableSeason(library: seasons, selected: selectedSeason)
    }

    /// Where the selected fileless season's gap read stands; nil for a
    /// library season.
    private var filelessGapRead: EpisodeGapsStore.GapRead? {
        episodeGaps.filelessGapRead(library: seasons, selected: selectedSeason)
    }

    private var strandedSelectionFallback: Season? {
        episodeGaps.strandedSelectionFallback(library: seasons, selected: selectedSeason, opening: openingSeasonNumber)
    }

    /// The rail has no card to move down to: Down from the season row goes
    /// on to the supporting rails. A fileless season's rail is empty while
    /// its read loads and when it has no cards; after a failed read, its
    /// Retry takes focus instead.
    private func railIsEmpty(_ gapMerge: EpisodeGapMerge) -> Bool {
        guard selectedFilelessSeason != nil else { return episodeWindow.episodes.isEmpty }
        return filelessGapRead != .failed && gapMerge.items.isEmpty
    }

    private func modeFocusChanged(_ focusedId: String?) {
        focusRegion.focusedModeId = focusedId
        guard let focusedId else {
            focusRegion.modeActivationTask?.cancel()
            focusRegion.modeActivationTask = nil
            if primaryFocusRegion == .mode {
                primaryFocusRegion = .outside
                pageScroller.unpin()
            }
            return
        }
        let previousRegion = primaryFocusRegion
        primaryFocusRegion = .mode
        if previousRegion == .outside || previousRegion == .supporting {
            pageScroller.scrollToTop(animated: true, pinning: true)
        } else if previousRegion != .mode {
            pageScroller.scrollToTop(animated: false, pinning: true)
        }
        scheduleModeActivation(for: focusedId)
    }

    /// The season pill stays selected while the hero shows series info, since
    /// the rail below still lists that season's episodes.
    private var selectedModeId: String {
        selectedSeason?.id ?? noSeasonModeId
    }

    /// A failed library refresh's message and its Retry.
    private func hierarchyErrorRow(_ message: String) -> some View {
        HStack {
            Text(message)
            Button(.commonRetry, action: retryHierarchy)
        }
        .font(.system(size: 18))
    }

    private func retryHierarchy() {
        userNavigated = true
        hierarchyRetryTask?.cancel()
        hierarchyRetryTask = Task { await onRetryHierarchy() }
    }

    private func setSeasonWatched(_ season: Season) {
        guard !isUpdatingWatched else { return }
        let played = !(season.userData?.played ?? false)
        isUpdatingWatched = true
        Task {
            defer { isUpdatingWatched = false }
            reportWatchedOutcome(await onSetSeasonWatched(season, played))
        }
    }

    private func toggleSeriesWatched() {
        guard !isUpdatingWatched else { return }
        isUpdatingWatched = true
        Task {
            defer { isUpdatingWatched = false }
            await onToggleSeriesWatched()
        }
    }

    private func toggleDisplayedEpisodeWatched() {
        guard let episode = displayedEpisode, !isUpdatingWatched else { return }
        let played = !(episode.userData?.played ?? false)
        isUpdatingWatched = true
        Task {
            defer { isUpdatingWatched = false }
            reportWatchedOutcome(await onSetEpisodeWatched(episode.contentId, played))
        }
    }

    private func reportWatchedOutcome(_ outcome: PersonalStateOutcome) {
        // An update requirement uses the shared notice, which names the
        // update instead of asking the viewer to check the connection.
        if outcome == .failed(nil) {
            watchedUpdateFailed = true
        } else {
            watchedNotice = PersonalStateNotice(outcome)
        }
    }

    /// `explicitly`: the viewer pressed Select on the pill, rather than
    /// focus resting on it.
    private func activateSeason(_ season: Season, explicitly: Bool = false) {
        focusRegion.modeActivationTask?.cancel()
        focusRegion.modeActivationTask = nil
        // A season picked in the season row folds the runs left open: a
        // Select press even on the season already selected, a resting focus
        // only on another one. Focus crossing into a neighbouring season on
        // the rail, then resting on its pill, picks nothing.
        if explicitly || season.contentId != selectedSeason?.contentId {
            episodeGaps.resetUnfoldedRuns()
        }
        // The rail moves to the season's first real episode, so the header
        // leaves any gap card, even when the season stays the same.
        focusedGapId = nil
        onActivateEpisode(nil)
        seasonSelection.select(season, load: onSelectSeason) { contentId in
            episodeScrollTarget = contentId
            onActivateEpisode(contentId)
            episodeScrollRequest &+= 1
        }
    }

    /// Season pills behave like tvOS tabs: resting focus activates one without
    /// requiring a second Select press. A short dwell prevents a fast sweep to
    /// Season 4 from loading Seasons 1–3 along the way; clicking remains instant.
    private func scheduleModeActivation(for modeId: String) {
        focusRegion.modeActivationTask?.cancel()
        focusRegion.modeActivationTask = nil
        guard modeId != (seasonSelection.latestSeasonId ?? selectedModeId) else { return }

        focusRegion.modeActivationTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled,
                  focusRegion.focusedModeId == modeId else { return }

            if let season = pickerSeason(modeId) {
                activateSeason(season)
            }
        }
    }

    /// One lazy native focus row spans the loaded season window. Season
    /// chips scroll this row rather than mounting a second horizontal pager.
    /// The rail's episodes with their gap cards, or a fileless season's
    /// gap cards alone, with a marker where it skips missing seasons.
    private var railGapMerge: EpisodeGapMerge {
        episodeGaps.markingSkippedSeasons(
            episodeGaps.merged(
                episodeWindow.episodes,
                spoilers: EpisodeSpoilerPreferences.shared.gapCardSettings,
                selectedSeasonId: selectedFilelessSeason?.contentId
            ),
            library: seasons,
            seriesPoster: EpisodeGapImage(url: detail.posterUrl, thumbhash: detail.posterThumbhash)
        )
    }

    @ViewBuilder
    private func episodeBody(_ gapMerge: EpisodeGapMerge) -> some View {
        let carouselEpisodes = episodeWindow.episodes
        // A fileless season's rail is its gap cards, read apart from the
        // library: a failed library refresh leaves their states in place.
        if let hierarchyError, carouselEpisodes.isEmpty, selectedFilelessSeason == nil {
            VStack(alignment: .leading, spacing: 18) {
                Text(hierarchyError)
                    .font(.system(size: 22))
                Button(.commonRetry, action: retryHierarchy)
            }
            .frame(maxWidth: .infinity, minHeight: episodeRailReservedHeight, alignment: .topLeading)
            .focusSection()
        } else if let season = selectedFilelessSeason, showsFilelessGapState(gapMerge) {
            // A fileless season with no cards: its read failed, is loading or
            // found nothing. A failed library refresh puts its error and
            // Retry first, inside the rail's reserved height: the season
            // row's focus pins the page, so anything below that height can
            // sit under the screen's edge, and Down lands here instead.
            VStack(alignment: .leading, spacing: 18) {
                if let hierarchyError {
                    hierarchyErrorRow(hierarchyError)
                }
                if filelessGapRead == .failed {
                    // The season's episodes could not be read: nothing was
                    // kept, and Retry reads them again.
                    Text(.detailErrorLoadEpisodes)
                        .foregroundStyle(Color.siloSecondaryText)
                    Button(.commonRetry) {
                        Task { await episodeGaps.load(EpisodeGapsSeason(season: season, series: detail, libraryId: libraryId)) }
                    }
                } else if isLoadingEpisodes || filelessGapRead == .loading {
                    // Gives way to the error row above it.
                    railPlaceholder
                        .frame(maxHeight: .infinity, alignment: .topLeading)
                        .clipped()
                } else {
                    Text(.detailEpisodesEmpty)
                        .font(.system(size: 22))
                        .foregroundStyle(Color.siloSecondaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(height: episodeRailReservedHeight, alignment: .topLeading)
            .focusSection()
        } else if isLoadingEpisodes && gapMerge.items.isEmpty {
            railPlaceholder
                .frame(height: episodeRailReservedHeight)
        } else if gapMerge.items.isEmpty {
            Text(.detailEpisodesEmpty)
                .font(.system(size: 22))
                .foregroundStyle(Color.siloSecondaryText)
                .frame(maxWidth: .infinity, minHeight: episodeRailReservedHeight, alignment: .topLeading)
        } else {
            SeasonSelectionReader(focus: focusRegion) { isSelectingSeason in
                TVEpisodeRail(
                    episodes: gapMerge.items,
                    onSelect: quickPlayEpisode,
                    onPlay: quickPlayEpisode,
                    onFocusedEpisodeChange: focusEpisode,
                    onSetWatched: onSetEpisodeWatched,
                    onSetFavorite: onSetEpisodeFavorite,
                    onSetWatchlist: onSetEpisodeWatchlist,
                    currentContentId: displayedEpisode?.contentId,
                    episodeLabels: detail.episodeLabels,
                    favoriteStates: episodeFavoriteStates,
                    watchlistStates: episodeWatchlistStates,
                    baseCardWidth: SiloTheme.thumbnailCardWidth,
                    cardHeightRatio: SiloTheme.thumbnailCardHeight / SiloTheme.thumbnailCardWidth,
                    cardSpacing: 40,
                    anchorsFocusedCard: true,
                    scrollRequest: episodeScrollRequest,
                    scrollTargetContentId: episodeScrollTarget,
                    selectionRequest: episodeSelectionRequest,
                    selectionTargetContentId: activeEpisodeContentId,
                    isSelectingSeason: isSelectingSeason,
                    onRequestPrevious: episodeWindow.previousSeason == nil ? nil : onLoadMoreEpisodes,
                    onRequestNext: episodeWindow.nextSeason == nil ? nil : onLoadMoreEpisodes,
                    gapEntries: gapMerge.entries,
                    gaps: episodeGaps,
                    seasonMarkers: gapMerge.seasonMarkers,
                    onSelectSeasonMarker: openSeasonMarker
                )
            }
            .episodeGapRequestErrorAlert(episodeGaps)
            .reloadsEpisodeGapRequests(episodeGaps)
            .retriesEpisodeGapRequestState(episodeGaps, seasonId: selectedSeason?.contentId)
            .onChange(of: seasons.map(\.contentId)) { _, _ in
                episodeGaps.resetUnfoldedRuns()
            }
            .onChange(of: carouselEpisodes.map(\.contentId), initial: true) { _, _ in
                episodeGaps.listEpisodes(carouselEpisodes)
            }
            .padding(.trailing, -TVDetailLayout.horizontalInset)
        }
    }

    private var railPlaceholder: some View {
        TVEpisodeRailPlaceholder(
            cardWidth: SiloTheme.thumbnailCardWidth
                * uiCustomization.cardPresentation.posterSize.scale,
            cardHeightRatio: SiloTheme.thumbnailCardHeight / SiloTheme.thumbnailCardWidth,
            cardSpacing: 40
        )
    }

    /// A fileless season's rail has no cards to show: its gap read failed,
    /// is loading, or found none.
    private func showsFilelessGapState(_ gapMerge: EpisodeGapMerge) -> Bool {
        selectedFilelessSeason != nil && (filelessGapRead == .failed || gapMerge.items.isEmpty)
    }

    /// The gap inputs of each season with real episodes in the rail, the
    /// selected season first.
    private var railGapSeasons: [EpisodeGapsSeason] {
        let numbers = Set(episodeWindow.episodes.map(\.seasonNumber))
        let loaded = seasons.filter { numbers.contains($0.seasonNumber) || $0.contentId == selectedSeason?.contentId }
            + (selectedFilelessSeason.map { [$0] } ?? [])
        let ordered = loaded.filter { $0.contentId == selectedSeason?.contentId }
            + loaded.filter { $0.contentId != selectedSeason?.contentId }
        return ordered.map { EpisodeGapsSeason(season: $0, series: detail, libraryId: libraryId) }
    }

    private var episodeRailReservedHeight: CGFloat {
        TVEpisodeRail.anchoredHeight(
            cardWidth: SiloTheme.thumbnailCardWidth * uiCustomization.cardPresentation.posterSize.scale,
            cardHeightRatio: SiloTheme.thumbnailCardHeight / SiloTheme.thumbnailCardWidth
        )
    }

    private var heroLift: CGFloat {
        TVDetailLayout.seriesHeroLift(for: uiCustomization.cardPresentation.posterSize)
    }

    private func focusSupportingRail() {
        guard primaryFocusRegion != .supporting else { return }
        // Used by the season row while episodes are still loading. The focus
        // engine snapshots scroll eligibility before delivering the move
        // command. Unlock now, then request Cast on the next main-loop turn so
        // its first focus update receives native reveal.
        pageScroller.unpin()
        primaryFocusRegion = .outside
        supportingRailFocusGeneration &+= 1
        let generation = supportingRailFocusGeneration
        DispatchQueue.main.async {
            guard supportingRailFocusGeneration == generation,
                  primaryFocusRegion == .outside else { return }
            supportingRailHandoffTarget = leadingSupportingRail
            supportingRailFocusRequest &+= 1
        }
    }

    private func focusEpisode(_ contentId: String?) {
        // Lazy row updates can briefly clear focus during fast lateral input.
        // Keep the viewport pinned until a real destination claims focus.
        guard let contentId else { return }
        seasonSelection.cancel()

        // Cancel a pending season-row -> Cast handoff once an episode claims focus.
        supportingRailFocusGeneration &+= 1
        let previousRegion = primaryFocusRegion
        primaryFocusRegion = .episodes
        switch previousRegion {
        case .mode:
            pageScroller.scrollToTop(animated: false, pinning: true)
        case .outside, .supporting:
            pageScroller.scrollToTop(animated: true, pinning: true)
        case .episodes:
            break
        }

        // A season marker has no episode or season of its own to show: the
        // hero keeps what it showed.
        guard !contentId.hasPrefix(SeasonGapMarker.idPrefix) else {
            focusedGapId = nil
            return
        }
        // A gap card has no episode to activate; the hero describes it
        // instead (see `heroGap`).
        let gap = gapEntries[contentId]
        focusedGapId = gap == nil ? nil : contentId
        // The focused card's season is the selected one, so the season row
        // and More act on it. A real card that is already the active episode
        // is not activated again, but a gap card focused meanwhile may have
        // selected its own season.
        let season = gap?.leadingGap.episode.seasonNumber
            ?? episodeWindow.episodes.first(where: { $0.contentId == contentId })?.seasonNumber
        if let season, season != selectedSeason?.seasonNumber {
            onSelectLoadedSeason?(season)
        }
        if let seasonId = gap?.leadingGap.seasonId {
            // Focus on a card, even the same one again, retries a
            // request-state read of its season that failed.
            Task { await episodeGaps.retryRequestState(for: seasonId) }
        }
        guard gap == nil, activeEpisodeContentId != contentId else { return }
        onActivateEpisode(contentId)
    }

    private func quickPlayEpisode(_ contentId: String) {
        seasonSelection.cancel()
        onActivateEpisode(contentId)
        let episode = episodeWindow.episodes.first(where: { $0.contentId == contentId })
        onPlayEpisode(
            contentId,
            episode.flatMap { selectedFileId(for: $0) },
            false
        )
    }

    private enum MoreAction: String {
        case episodeWatched, watched, seriesWatched, watchParty, shuffleSeason, shuffleSeries,
            favorite, translate, notInterested
    }

    private var canShuffleSeries: Bool {
        ShuffleFeatureStore.shared.supports(.series)
            && ShuffleAvailability.hasEnoughToShuffle(playableCount: seasons.reduce(0) { $0 + $1.episodeCount })
    }

    /// The season on screen, when it has at least two episodes with files.
    private var shuffleSeason: Season? {
        guard let selectedSeason, !selectsUnavailableSeason,
              ShuffleFeatureStore.shared.supports(.season), !isLoadingEpisodes else { return nil }
        let playable = episodes.filter {
            $0.seasonNumber == selectedSeason.seasonNumber && !($0.files ?? []).isEmpty
        }
        return ShuffleAvailability.hasEnoughToShuffle(playableCount: playable.count) ? selectedSeason : nil
    }

    /// "S1·E2" ("S1·E4–E5" for a multi-episode video, whose row marking
    /// watched covers every episode), or the air date for a date-labeled
    /// series (sports).
    private func episodeCode(for episode: EpisodeListItem) -> String {
        EpisodeLabel.text(
            season: episode.seasonNumber, episode: episode.episodeNumber, end: episode.episodeNumberEnd,
            style: .dotted, labels: detail.episodeLabels, airDate: episode.airDate, locale: locale
        )
    }

    private func episodeMenuDetail(for episode: EpisodeListItem) -> String {
        let code = episodeCode(for: episode)
        let title = episode.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return code }
        return AppLanguage.string(.detailEpisodeCardTitle(code, title), locale: locale)
    }

    private func episodeCountDetail(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return AppLanguage.string(
            .detailEpisodeCount(count: count, LocaleFormat.integer(count, locale: locale)),
            locale: locale
        )
    }

    private func scopeSummary(season: Season) -> String {
        [
            season.displayName(locale: locale),
            AppLanguage.string(.detailAudiobookSeries, locale: locale),
        ].joined(separator: " · ")
    }

    @Environment(AppRouter.self) private var partyRouter
    @Environment(\.browseLibraryId) private var partyLibraryId

    private var moreMenu: some View {
        TVCircleMenuButton(
            title: AppLanguage.string(.detailMore, locale: locale),
            accessibilityLabel: AppLanguage.string(.detailMoreOptions, locale: locale),
            stabilizesFocusMotion: true,
            items: {
                var items: [TVActionPopoverItem] = []

                // Section 1: Watch state (current episode 1-click, bulk Season/Series drill-in).
                if let episode = menuEpisode {
                    let isEpisodeWatched = episode.userData?.played ?? false
                    items.append(TVActionPopoverItem(
                        id: MoreAction.episodeWatched.rawValue,
                        title: AppLanguage.string(
                            isEpisodeWatched ? .detailMoreMarkEpisodeUnwatched : .detailMoreMarkEpisodeWatched,
                            locale: locale
                        ),
                        detail: episodeMenuDetail(for: episode),
                        systemImage: isEpisodeWatched ? "checkmark.circle.fill" : "checkmark.circle",
                        isEnabled: !isUpdatingWatched
                    ))
                }

                let totalEpisodeCount = seasons.reduce(0) { $0 + $1.episodeCount }
                let seriesWatchedItem = TVActionPopoverItem(
                    id: MoreAction.seriesWatched.rawValue,
                    title: AppLanguage.string(
                        isSeriesWatched ? .detailMoreMarkSeriesUnwatched : .detailMoreMarkSeriesWatched,
                        locale: locale
                    ),
                    detail: episodeCountDetail(totalEpisodeCount),
                    systemImage: isSeriesWatched ? "checkmark.circle.fill" : "checkmark.circle",
                    isEnabled: !isUpdatingWatched
                )
                if let selectedSeason, !selectsUnavailableSeason {
                    let seasonWatchedItem = TVActionPopoverItem(
                        id: MoreAction.watched.rawValue,
                        title: AppLanguage.string(
                            isSeasonWatched
                                ? .detailMoreMarkNamedSeasonUnwatched(selectedSeason.displayName(locale: locale))
                                : .detailMoreMarkNamedSeasonWatched(selectedSeason.displayName(locale: locale)),
                            locale: locale
                        ),
                        detail: episodeCountDetail(selectedSeason.episodeCount),
                        systemImage: isSeasonWatched ? "checkmark.circle.fill" : "checkmark.circle",
                        isEnabled: !isUpdatingWatched && selectedSeason.episodeCount > 0
                    )
                    let watchedTitle = AppLanguage.string(.detailWatched, locale: locale)
                    items.append(TVActionPopoverItem(
                        id: "watched-submenu",
                        title: watchedTitle,
                        detail: scopeSummary(season: selectedSeason),
                        systemImage: "checklist",
                        isEnabled: !isUpdatingWatched,
                        children: [seasonWatchedItem, seriesWatchedItem]
                    ))
                } else {
                    items.append(seriesWatchedItem)
                }

                // Section 2: Playback modes (Shuffle, Watch Party).
                var startedPlaybackSection = false
                if let season = shuffleSeason {
                    items.append(TVActionPopoverItem(
                        id: MoreAction.shuffleSeason.rawValue,
                        title: AppLanguage.string(.detailMoreShuffleSeason(season.displayName(locale: locale)), locale: locale),
                        systemImage: "shuffle",
                        isEnabled: !shuffleLauncher.isStarting,
                        startsSection: !startedPlaybackSection
                    ))
                    startedPlaybackSection = true
                }
                if canShuffleSeries {
                    items.append(TVActionPopoverItem(
                        id: MoreAction.shuffleSeries.rawValue,
                        title: AppLanguage.string(.detailMoreShuffleSeries, locale: locale),
                        systemImage: "shuffle",
                        isEnabled: !shuffleLauncher.isStarting,
                        startsSection: !startedPlaybackSection
                    ))
                    startedPlaybackSection = true
                }
                if WatchPartyEntry.isAvailable, let episode = menuEpisode {
                    items.append(TVActionPopoverItem(
                        id: MoreAction.watchParty.rawValue,
                        title: WatchPartyEntry.actionTitle,
                        detail: episodeCode(for: episode),
                        systemImage: "person.3",
                        startsSection: !startedPlaybackSection
                    ))
                    startedPlaybackSection = true
                }

                // Section 3: Personal & utility.
                items.append(TVActionPopoverItem(
                    id: MoreAction.favorite.rawValue,
                    title: AppLanguage.string(
                        isFavorite ? .detailMoreRemoveFavorite : .detailMoreAddFavorite,
                        locale: locale
                    ),
                    systemImage: isFavorite ? "heart.fill" : "heart",
                    startsSection: true
                ))
                let collectionChildren: [TVActionPopoverItem] = {
                    let loadingTitle = AppLanguage.string(.collectionsAddToLoading, locale: locale)
                    guard let model = collectionsModel else {
                        return [TVActionPopoverItem(id: "col:loading", title: loadingTitle, isEnabled: false)]
                    }
                    if model.isLoading && !model.hasLoaded {
                        return [TVActionPopoverItem(id: "col:loading", title: loadingTitle, isEnabled: false)]
                    }
                    if !model.hasLoaded {
                        var rows: [TVActionPopoverItem] = []
                        if let error = model.loadErrorMessage ?? model.errorMessage {
                            rows.append(TVActionPopoverItem(id: "col:error", title: error, isEnabled: false))
                        }
                        rows.append(TVActionPopoverItem(id: "col:retry", title: AppLanguage.string(.commonRetry, locale: locale), systemImage: "arrow.clockwise"))
                        return rows
                    }
                    if model.entries.isEmpty {
                        return [
                            TVActionPopoverItem(
                                id: "col:empty",
                                title: AppLanguage.string(.collectionsAddToEmptyTv, locale: locale),
                                isEnabled: false
                            ),
                            TVActionPopoverItem(
                                id: "col:close",
                                title: AppLanguage.string(.commonBack, locale: locale),
                                systemImage: "chevron.left",
                                navigatesBack: true
                            ),
                        ]
                    }
                    var rows = model.entries.map { entry in
                        let isUnconfirmed = model.unconfirmedCollectionIds.contains(entry.id)
                        let systemImage: String = isUnconfirmed
                            ? "exclamationmark.triangle"
                            : (entry.containsItem == nil ? "folder.badge.plus" : "folder")
                        return TVActionPopoverItem(
                            id: "col:\(entry.id)",
                            title: entry.collection.name,
                            detail: entry.itemCount.map { count in
                                AppLanguage.string(
                                    .collectionsItemCount(count: count, LocaleFormat.groupedCount(count, locale: locale)),
                                    locale: locale
                                )
                            },
                            systemImage: systemImage,
                            isSelected: !isUnconfirmed && entry.containsItem == true,
                            isEnabled: !model.busyCollectionIds.contains(entry.id) && !isUnconfirmed
                        )
                    }
                    if !model.unconfirmedCollectionIds.isEmpty && !model.isLoading {
                        rows.insert(
                            TVActionPopoverItem(id: "col:retry", title: AppLanguage.string(.commonRetry, locale: locale), systemImage: "arrow.clockwise"),
                            at: 0
                        )
                    }
                    return rows
                }()
                let emptyCollectionsHint: String? = {
                    guard let model = collectionsModel,
                          model.hasLoaded,
                          model.errorMessage == nil,
                          model.entries.isEmpty else { return nil }
                    return AppLanguage.string(.collectionsAddToEmptyTv, locale: locale)
                }()
                items.append(TVActionPopoverItem(
                    id: "add-to-collection-submenu",
                    title: AppLanguage.string(.collectionsAddToTitle, locale: locale),
                    detail: emptyCollectionsHint,
                    systemImage: "folder.badge.plus",
                    children: collectionChildren
                ))
                if onTranslateDescription != nil, heroGap == nil {
                    items.append(TVActionPopoverItem(
                        id: MoreAction.translate.rawValue,
                        title: AppLanguage.string(.detailMoreTranslate, locale: locale),
                        systemImage: MachineTranslation.symbol
                    ))
                }
                if let isNotInterested, onToggleNotInterested != nil {
                    items.append(TVActionPopoverItem(
                        id: MoreAction.notInterested.rawValue,
                        title: AppLanguage.string(
                            isNotInterested ? .cardMenuShowInRecommendations : .cardMenuNotInterested,
                            locale: locale
                        ),
                        systemImage: isNotInterested ? "hand.thumbsup" : "hand.thumbsdown"
                    ))
                }
                return items
            },
            onOpen: {
                let targetId = detail.seriesId ?? detail.contentId
                if collectionsModel == nil || collectionsModel?.contentId != targetId {
                    let model = AddToCollectionModel(contentId: targetId)
                    collectionsModel = model
                    Task { await model.load() }
                } else if let model = collectionsModel, !model.isLoading, !model.isCreating, model.busyCollectionIds.isEmpty {
                    Task { await model.load() }
                }
            },
            onSelect: { item in
                if item.id == "col:close" {
                    return
                }
                if item.id == "col:retry" {
                    if let model = collectionsModel {
                        Task { await model.load() }
                    }
                    return
                }
                if item.id.hasPrefix("col:") {
                    let colId = String(item.id.dropFirst(4))
                    if let model = collectionsModel {
                        Task { await model.toggle(collectionId: colId) }
                    }
                    return
                }
                switch MoreAction(rawValue: item.id) {
                case .episodeWatched:
                    guard menuEpisode != nil else { return }
                    toggleDisplayedEpisodeWatched()
                case .watched:
                    if let selectedSeason { setSeasonWatched(selectedSeason) }
                case .seriesWatched:
                    toggleSeriesWatched()
                case .watchParty:
                    if let episode = menuEpisode {
                        WatchPartyEntry.open(contentId: episode.contentId, title: episode.title ?? "Episode", type: "episode", // i18n-ignore: watch-party payload (D44)
                            fileId: watchPartyFileId(for: episode), libraryId: partyLibraryId,
                            preview: WatchPartySelectedItem(previewing: episode, series: detail, seasons: seasons),
                            router: partyRouter)
                    }
                case .shuffleSeason:
                    if let season = shuffleSeason {
                        shuffleLauncher.start(ShuffleScopeRequest(kind: .season, id: season.contentId), router: partyRouter)
                    }
                case .shuffleSeries:
                    shuffleLauncher.start(
                        ShuffleScopeRequest(kind: .series, id: detail.seriesId ?? detail.contentId),
                        router: partyRouter
                    )
                case .favorite:
                    onToggleFavorite()
                case .translate:
                    onTranslateDescription?()
                case .notInterested:
                    onToggleNotInterested?()
                case .none:
                    break
                }
            }
        )
    }

    // MARK: - Episode state and version selection

    private var suggestedEpisode: EpisodeListItem? {
        episodes.preferredResumeEpisode()
    }

    /// The episode the More menu's episode actions act on: none while a gap
    /// card has focus, since the hero then describes the gap, not the
    /// episode still active behind it.
    private var menuEpisode: EpisodeListItem? {
        heroGap == nil ? displayedEpisode : nil
    }

    private var displayedEpisode: EpisodeListItem? {
        // A folded episode (E16 of E15–E16) shows its row's video.
        if let activeEpisodeContentId,
           let active = episodeWindow.episodes.row(for: activeEpisodeContentId) {
            return active
        }
        return suggestedEpisode
    }

    private var playbackEpisode: EpisodeListItem? {
        displayedEpisode
    }

    private var matchingPlaybackDetail: ItemDetail? {
        guard let playbackEpisode,
              nextUpPlaybackDetail?.contentId == playbackEpisode.contentId else {
            return nil
        }
        return nextUpPlaybackDetail
    }

    private var matchingCatalogDetail: ItemDetail? {
        guard let playbackEpisode,
              nextUpCatalogDetail?.contentId == playbackEpisode.contentId else {
            return nil
        }
        return nextUpCatalogDetail
    }

    private var nextUpVersions: [FileVersion] {
        matchingPlaybackDetail?.versions ?? []
    }

    private var effectiveNextUpVersion: FileVersion? {
        DetailVersionSelection.displayVersion(
            versions: nextUpVersions,
            selectedFileId: selectedNextUpFileId,
            lastFileId: matchingPlaybackDetail?.userData?.lastFileId,
            lastFileInProgress: matchingPlaybackDetail?.userData?.hasResumePoint ?? false,
            preferredQualityId: PlayerSettings.shared.connectionPreferredQuality,
            editionId: selectedNextUpEditionId,
            lastEditionKey: matchingPlaybackDetail?.userData?.lastEditionKey,
            variants: matchingPlaybackDetail?.playbackVariants
        )
    }

    /// The file a party starts from: the one the page shows once the viewer
    /// picked an edition or a version for this episode, else the server's.
    private func watchPartyFileId(for episode: EpisodeListItem) -> Int? {
        if let pinned = selectedFileId(for: episode) { return pinned }
        guard selectedNextUpEditionId != nil,
              matchingPlaybackDetail?.contentId == episode.contentId else { return nil }
        return effectiveNextUpVersion?.fileId
    }

    private func selectedFileId(for episode: EpisodeListItem) -> Int? {
        // Never carry a file choice from the previously focused episode into
        // a quick Play that arrives before the new playback detail is ready.
        guard matchingPlaybackDetail?.contentId == episode.contentId,
              let selectedNextUpFileId else { return nil }
        return nextUpVersions.contains(where: { $0.fileId == selectedNextUpFileId })
            ? selectedNextUpFileId
            : nil
    }

    private func seasonLabel(_ season: Season) -> String {
        if let title = season.title, !title.isEmpty { return title }
        if season.seasonNumber == 0 { return AppLanguage.string(.detailSpecials, locale: locale) }
        return AppLanguage.string(.detailSeason(LocaleFormat.integer(season.seasonNumber, locale: locale)), locale: locale)
    }

    // MARK: - Supporting rails

    private func supportingRailDidFocus(centerFirstSection: Bool) {
        primaryFocusRegion = .supporting
        if centerFirstSection {
            pageScroller.center(supportingAnchorId)
        } else {
            pageScroller.unpin()
        }
    }

    /// The rails below the episodes that can lead the supporting sections,
    /// in page order.
    private enum SupportingRail { case cast, collections, trailers, similar }

    /// The first supporting section: it takes the season row's handoff and
    /// anchors the first reveal.
    private var leadingSupportingRail: SupportingRail {
        if hasCast { return .cast }
        if ItemCollectionsRowContent(itemCollections) != nil { return .collections }
        return trailerEntries.isEmpty ? .similar : .trailers
    }

    private func leadsSupportingRails(_ rail: SupportingRail) -> Bool {
        leadingSupportingRail == rail
    }

    /// The handoff token for `rail`, nonzero only for the rail the last
    /// handoff was meant for, and only while it still leads.
    private func handoffRequest(for rail: SupportingRail) -> Int {
        supportingRailHandoffTarget == rail && leadsSupportingRails(rail) ? supportingRailFocusRequest : 0
    }

    @ViewBuilder
    private var collectionsSection: some View {
        if let collections = ItemCollectionsRowContent(itemCollections) {
            TVItemCollectionsRow(
                content: collections,
                focusRequest: handoffRequest(for: .collections),
                onFocusChange: { focused in
                    guard focused else { return }
                    supportingRailDidFocus(centerFirstSection: leadsSupportingRails(.collections))
                }
            )
            .tvDetailScrollAnchor(pageScroller, id: supportingAnchorId, when: leadsSupportingRails(.collections))
        }
    }

    private var similarSection: some View {
        TVSimilarRail(
            contentId: detail.contentId,
            title: AppLanguage.string(.detailRecommendedSeries, locale: locale),
            onSelect: onNavigateToItem,
            focusRequest: handoffRequest(for: .similar),
            onFocusChange: { focused in
                guard focused else { return }
                supportingRailDidFocus(centerFirstSection: leadsSupportingRails(.similar))
            }
        )
        .tvDetailScrollAnchor(pageScroller, id: supportingAnchorId, when: leadsSupportingRails(.similar))
    }

    private var trailersSection: some View {
        TVTrailersRail(
            entries: trailerEntries,
            onSelect: onSelectTrailer,
            focusScale: 1.0,
            focusRequest: handoffRequest(for: .trailers),
            onFocusChange: { focused in
                guard focused else { return }
                supportingRailDidFocus(centerFirstSection: leadsSupportingRails(.trailers))
            }
        )
        .tvDetailScrollAnchor(pageScroller, id: supportingAnchorId, when: leadsSupportingRails(.trailers))
    }

    private func castSection(cast: [CastMember]) -> some View {
        VStack(alignment: .leading, spacing: TVDetailLayout.sectionHeaderSpacing) {
            TVSectionHeader(title: AppLanguage.string(.detailCast, locale: locale))
            TVDetailCastRail(
                cast: cast,
                onTap: onPersonTap,
                focusRequest: handoffRequest(for: .cast),
                onFocusChange: { focused in
                    guard focused else { return }
                    supportingRailDidFocus(centerFirstSection: true)
                }
            )
        }
        .padding(.top, 20)
        .tvDetailScrollAnchor(pageScroller, id: supportingAnchorId)
    }

    private var hasCast: Bool {
        !(detail.cast?.isEmpty ?? true)
    }

    private var detailsSection: some View {
        VStack(alignment: .leading, spacing: TVDetailLayout.sectionHeaderSpacing) {
            TVSectionHeader(title: AppLanguage.string(.detailDetails, locale: locale))
            TVDetailFactsSection(detail: detail, showsOverview: true, overviewStatus: synopsisStatus)
        }
    }
}

/// Hands `isSelectingSeason` to the episode rail, so a season-row focus
/// change re-evaluates the rail and not the whole series page.
private struct SeasonSelectionReader<Content: View>: View {
    let focus: TVSeriesDetailView.FocusRegionBox
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(focus.isSelectingSeason)
    }
}

/// The series page's season tabs. Their focus and focus paint live here
/// rather than on the page, so moving through them re-evaluates only this
/// row: a whole-page rebuild on each move dropped frames on older Apple TVs.
private struct TVSeriesSeasonRow: View {
    struct Tab: Identifiable {
        let id: String
        let title: String
        let isWatched: Bool
        let canSetWatched: Bool
        /// Set for a missing or upcoming season, a run of missing seasons
        /// and its Fold entries.
        var gapKind: SeasonGapPillKind? = nil
        var accessibilityLabel: String? = nil
        /// An upcoming season's premiere date, shown after its name.
        var date: String? = nil
        /// The tab that takes focus after this one is selected (and goes
        /// away).
        var focusAfterSelect: String? = nil
    }

    let tabs: [Tab]
    let selectedId: String
    /// The selected season, nil while none is. The row scrolls to the
    /// selection when this changes, not when a run folding or unfolding
    /// only moves the selection between the run and its season: the Fold
    /// entry's handoff owns the viewport then.
    let selectedSeasonId: String?
    /// True while the episode row has nothing focusable, so Down goes on to
    /// the supporting rails below the locked viewport.
    let handsDownToSupporting: Bool
    let onSelect: (String) -> Void
    let onToggleWatched: (String) -> Void
    let onMoveDownPastEmptyEpisodes: () -> Void
    let onFocusChange: (String?) -> Void
    /// Moves focus to a tab from outside the row (a rail marker standing
    /// for it was selected); a new count repeats it.
    var focusRequest: FocusRequest? = nil

    struct FocusRequest: Equatable {
        let id: String
        let count: Int
    }

    @Namespace private var focusNamespace
    @FocusState private var focusedId: String?
    @State private var presentedFocusedId: String?
    @State private var focusAppearanceTask: Task<Void, Never>?
    @State private var hasPositioned = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(tabs) { tab in
                        Group {
                            if let kind = tab.gapKind {
                                TVSeasonGapTab(
                                    kind: kind,
                                    title: tab.title,
                                    date: tab.date,
                                    isSelected: selectedId == tab.id,
                                    rendersFocusedAppearance: presentedFocusedId == tab.id,
                                    action: { select(tab, proxy: proxy) }
                                )
                                .accessibilityLabel(tab.accessibilityLabel ?? tab.title)
                            } else {
                                TVSeriesModeTab(
                                    title: tab.title,
                                    isSelected: selectedId == tab.id,
                                    rendersFocusedAppearance: presentedFocusedId == tab.id,
                                    action: { select(tab, proxy: proxy) }
                                )
                            }
                        }
                        .id(tab.id)
                        .focused($focusedId, equals: tab.id)
                        .contextMenu {
                            if tab.gapKind == nil { watchedMenuItem(for: tab) }
                        }
                        // The episode row is entered natively and lands on its
                        // anchored card. Only a row with nothing focusable
                        // (still loading, or empty) needs Down handed on to
                        // the supporting rails below the locked viewport.
                        .onMoveCommand { direction in
                            guard direction == .down, handsDownToSupporting else { return }
                            onMoveDownPastEmptyEpisodes()
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollClipDisabled()
            .focusScope(focusNamespace)
            .focusSection()
            .defaultFocus($focusedId, selectedId, priority: .userInitiated)
            .onAppear {
                guard selectedSeasonId != nil else { return }
                proxy.scrollTo(selectedId, anchor: .center)
                hasPositioned = true
            }
            .onChange(of: selectedId) { _, newId in
                // A click activates immediately, before the focus-paint dwell
                // finishes. Promote that one focused tab without allowing an
                // independently cached highlight to survive on the old tab.
                if focusedId == newId {
                    focusAppearanceTask?.cancel()
                    focusAppearanceTask = nil
                    presentedFocusedId = newId
                }
            }
            .onChange(of: selectedSeasonId) { _, seasonId in
                guard seasonId != nil else { return }
                if hasPositioned {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: SiloTheme.fastDuration)) {
                        proxy.scrollTo(selectedId, anchor: .center)
                    }
                } else {
                    proxy.scrollTo(selectedId, anchor: .center)
                    hasPositioned = true
                }
            }
            .onChange(of: focusedId) { _, id in
                updateFocusAppearance(for: id)
                onFocusChange(id)
            }
            .onChange(of: focusRequest) { _, request in
                guard let request else { return }
                // The tab may be new (an unfolded run's Fold tab): hand it
                // focus once the row has it.
                DispatchQueue.main.async {
                    proxy.scrollTo(request.id, anchor: .center)
                    focusedId = request.id
                }
            }
            .onDisappear {
                focusAppearanceTask?.cancel()
                focusAppearanceTask = nil
                presentedFocusedId = nil
            }
        }
    }

    private func select(_ tab: Tab, proxy: ScrollViewProxy) {
        onSelect(tab.id)
        if let target = tab.focusAfterSelect {
            // The tab goes away with this selection; once the row has its
            // new tabs, bring the target into view and hand it focus.
            DispatchQueue.main.async {
                proxy.scrollTo(target, anchor: .center)
                focusedId = target
            }
        }
    }

    private func watchedMenuItem(for tab: Tab) -> some View {
        Button {
            onToggleWatched(tab.id)
        } label: {
            Label(
                tab.isWatched
                    ? LocalizedStringResource.detailMoreMarkSeasonUnwatched
                    : .detailMoreMarkSeasonWatched,
                systemImage: tab.isWatched ? "checkmark.circle.fill" : "checkmark.circle"
            )
        }
        .disabled(!tab.canSetWatched)
    }

    /// Own the row's focus paint in one place so rapid lateral input can show
    /// at most one white pill. The short dwell still filters the sub-frame
    /// focus offer produced by a downward gesture into the episode rail.
    private func updateFocusAppearance(for id: String?) {
        focusAppearanceTask?.cancel()
        focusAppearanceTask = nil
        presentedFocusedId = nil

        guard let id else { return }
        if id == selectedId {
            presentedFocusedId = id
            return
        }

        focusAppearanceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled, focusedId == id else { return }
            presentedFocusedId = id
            focusAppearanceTask = nil
        }
    }
}

/// Season tab shared by Series detail and the Watch Party picker. It changes
/// fill and outline on focus without scaling, so neighboring tabs never move.
struct TVSeriesModeTab: View {
    let title: String
    let isSelected: Bool
    let rendersFocusedAppearance: Bool
    /// The hero's episode tabs use a compact size that fits a synopsis line.
    var fontSize: CGFloat = 22
    var height: CGFloat = 52
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: fontSize, weight: isSelected ? .semibold : .medium))
                .padding(.horizontal, height < 52 ? 20 : 24)
                .frame(height: height)
        }
        .buttonStyle(
            TVSeriesModeTabStyle(
                isSelected: isSelected,
                rendersFocusedAppearance: rendersFocusedAppearance
            )
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A season row tab for a missing or upcoming season, a run of missing
/// seasons, or a Fold entry: the season tab's size and focus fill, in the
/// gap pills' colours (amber, or white for upcoming).
private struct TVSeasonGapTab: View {
    let kind: SeasonGapPillKind
    let title: String
    let date: String?
    let isSelected: Bool
    let rendersFocusedAppearance: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            SeasonGapPillLabel(kind: kind, title: title, date: date, isFilled: rendersFocusedAppearance, iconSize: 20)
                .font(.system(size: 22, weight: isSelected ? .semibold : .medium))
                .padding(.horizontal, 24)
                .frame(height: 52)
        }
        .buttonStyle(TVSeasonGapTabStyle(kind: kind, isSelected: isSelected, rendersFocusedAppearance: rendersFocusedAppearance))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct TVSeasonGapTabStyle: ButtonStyle {
    let kind: SeasonGapPillKind
    let isSelected: Bool
    let rendersFocusedAppearance: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(rendersFocusedAppearance ? .black : .white)
            .background(
                SeasonGapPillBackground(kind: kind, isFilled: rendersFocusedAppearance, lineWidth: 2)
                    .overlay {
                        // The selected season keeps a light fill, as library tabs do.
                        if isSelected && !rendersFocusedAppearance {
                            Capsule().fill(Color.white.opacity(0.15))
                        }
                    }
            )
            .shadow(
                color: Color.black.opacity(rendersFocusedAppearance ? 0.28 : 0),
                radius: rendersFocusedAppearance ? 10 : 0,
                y: rendersFocusedAppearance ? 4 : 0
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .focusEffectDisabled()
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: rendersFocusedAppearance)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isSelected)
    }
}

private struct TVSeriesModeTabStyle: ButtonStyle {
    let isSelected: Bool
    let rendersFocusedAppearance: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(rendersFocusedAppearance ? .black : .white)
            .background(
                Capsule().fill(
                    rendersFocusedAppearance
                        ? Color.white
                        : (isSelected ? Color.white.opacity(0.20) : Color.white.opacity(0.05))
                )
            )
            .shadow(
                color: Color.black.opacity(rendersFocusedAppearance ? 0.28 : 0),
                radius: rendersFocusedAppearance ? 10 : 0,
                y: rendersFocusedAppearance ? 4 : 0
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .focusEffectDisabled()
            .animation(
                .easeOut(duration: SiloTheme.fastDuration),
                value: rendersFocusedAppearance
            )
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isSelected)
    }
}
/// A multi-episode video's episode tabs in the Series hero, under its
/// synopsis. Focus selects: the hero shows the focused tab's episode.
struct TVHeroEpisodePartTabs: View {
    let parts: [EpisodePart]
    let selectedId: String
    let onSelect: (String) -> Void
    var onFocusChange: ((Bool) -> Void)? = nil

    @FocusState private var focusedId: String?
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // A video can hold up to 11 episodes, more tabs than the hero's
        // column fits, so the row scrolls like the season tabs do.
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(parts) { part in
                        TVSeriesModeTab(
                            title: AppLanguage.string(part.tabCode, locale: locale),
                            isSelected: part.contentId == selectedId,
                            rendersFocusedAppearance: focusedId == part.contentId,
                            fontSize: 20,
                            height: 38,
                            action: { onSelect(part.contentId) }
                        )
                        .id(part.contentId)
                        .focused($focusedId, equals: part.contentId)
                        .accessibilityLabel(part.tabSpoken(locale: locale))
                        .accessibilityAddTraits(part.contentId == selectedId ? .isSelected : [])
                    }
                }
            }
            // The focused tab's lift draws past the row, as on the season tabs.
            .scrollClipDisabled()
            .focusSection()
            // Focus entering the row lands on the selected tab, not the nearest
            // one: focus selects, so landing elsewhere would switch the episode.
            .defaultFocus($focusedId, selectedId, priority: .userInitiated)
            .onAppear {
                proxy.scrollTo(selectedId, anchor: .center)
            }
            .onChange(of: selectedId) { _, id in
                withAnimation(reduceMotion ? nil : .easeOut(duration: SiloTheme.fastDuration)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
            .onChange(of: focusedId) { oldId, id in
                let wasFocused = oldId != nil
                let isFocused = id != nil
                if wasFocused != isFocused {
                    onFocusChange?(isFocused)
                }
                guard let id, parts.contains(where: { $0.contentId == id }) else { return }
                onSelect(id)
            }
        }
    }
}
#endif
