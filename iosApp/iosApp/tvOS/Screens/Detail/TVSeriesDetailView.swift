#if os(tvOS)
import SwiftUI
import UIKit

/// Single-page Series experience. Episode focus updates the hero details and
/// selectors in place; Select quick-plays without pushing a second page.
/// The series overview lives permanently in the Details section below the fold.
struct TVSeriesDetailView: View {
    private enum PrimaryFocusRegion {
        case outside
        case mode
        case episodes
        case supporting
    }

    /// Owns only the outer vertical UIScrollView. Locking this concrete scroll
    /// view leaves every nested horizontal season/episode rail fully native.
    ///
    /// Every page-level trip — the return to the hero and the descent that
    /// centers the Cast section — runs through this one animator slot. A new
    /// trip stops the current one at its presentation position first, so a
    /// rapid reversal in either direction continues from where the page
    /// visibly is instead of letting two animations race to the finish.
    private final class PageScrollCoordinator {
        weak var scrollView: UIScrollView?
        /// Marker view laid out behind the first supporting section; its frame converted
        /// into the scroll view gives the centering target in content space.
        weak var supportingAnchorView: UIView?
        private var pageAnimator: UIViewPropertyAnimator?
        private var animationGeneration = 0
        private(set) var primaryOwnsViewport = false

        func attach(_ scrollView: UIScrollView) {
            guard self.scrollView !== scrollView else { return }
            stopPageAnimation()
            self.scrollView = scrollView
            if primaryOwnsViewport {
                pinTopAndLock()
            }
        }

        func enterPrimary(animated: Bool, reduceMotion: Bool) {
            primaryOwnsViewport = true
            // Moves between rows inside the fixed viewport (Season row <->
            // Episodes) ask for `animated: false` because the page should
            // already be resting at the top. On a double Up from Cast the
            // first press's return trip is still mid-flight; jumping now is
            // the snap. Finish that trip as an animation from wherever the
            // page visibly is instead.
            let continuesInFlightTrip = pageAnimator?.state == .active
            stopPageAnimation()
            guard let scrollView else { return }

            scrollView.isScrollEnabled = true
            let target = topOffset(in: scrollView)
            guard animated || continuesInFlightTrip,
                  !reduceMotion,
                  abs(scrollView.contentOffset.y - target.y) > 0.5 else {
                scrollView.setContentOffset(target, animated: false)
                scrollView.isScrollEnabled = false
                return
            }

            animatePage(to: target) { [weak self, weak scrollView] in
                guard let self, self.primaryOwnsViewport, let scrollView else { return }
                scrollView.setContentOffset(
                    self.topOffset(in: scrollView),
                    animated: false
                )
                scrollView.isScrollEnabled = false
            }
        }

        /// Centers the first supporting section after focus leaves the top viewport.
        /// Runs in the same animator slot as the return trip so that an Up
        /// press mid-descent stops this motion where it is and the return
        /// starts from that exact offset.
        func revealSupporting(reduceMotion: Bool) {
            primaryOwnsViewport = false
            stopPageAnimation()
            guard let scrollView, let supportingAnchorView else { return }

            scrollView.isScrollEnabled = true
            let target = centeredOffset(for: supportingAnchorView, in: scrollView)
            guard !reduceMotion,
                  abs(scrollView.contentOffset.y - target.y) > 0.5 else {
                scrollView.setContentOffset(target, animated: false)
                return
            }

            // No settle write here. The model offset is already at `target`
            // once the animation block runs, so the focus engine's own reveal
            // for the Cast card sees it as visible and stays quiet, while a
            // later move on to Trailers or Similar must be allowed to win.
            animatePage(to: target) {}
        }

        func releasePrimary() {
            primaryOwnsViewport = false
            stopPageAnimation()
            scrollView?.isScrollEnabled = true
        }

        func detach() {
            primaryOwnsViewport = false
            stopPageAnimation()
            scrollView?.isScrollEnabled = true
            scrollView = nil
        }

        private func animatePage(to target: CGPoint, onSettle: @escaping () -> Void) {
            guard let scrollView else { return }
            animationGeneration &+= 1
            let generation = animationGeneration
            let timing = UICubicTimingParameters(
                controlPoint1: CGPoint(x: 0.4, y: 0),
                controlPoint2: CGPoint(x: 0.2, y: 1)
            )
            let animator = UIViewPropertyAnimator(
                duration: 0.55,
                timingParameters: timing
            )
            pageAnimator = animator
            animator.addAnimations { [weak scrollView] in
                scrollView?.setContentOffset(target, animated: false)
            }
            animator.addCompletion { [weak self] _ in
                guard let self, self.animationGeneration == generation else { return }
                self.pageAnimator = nil
                onSettle()
            }
            animator.startAnimation()
        }

        private func pinTopAndLock() {
            guard let scrollView else { return }
            scrollView.setContentOffset(topOffset(in: scrollView), animated: false)
            scrollView.isScrollEnabled = false
        }

        private func stopPageAnimation() {
            animationGeneration &+= 1
            guard let pageAnimator else { return }
            self.pageAnimator = nil
            if pageAnimator.state == .active {
                pageAnimator.stopAnimation(false)
                pageAnimator.finishAnimation(at: .current)
            } else {
                pageAnimator.stopAnimation(true)
            }
        }

        private func topOffset(in scrollView: UIScrollView) -> CGPoint {
            CGPoint(
                x: scrollView.contentOffset.x,
                y: -scrollView.adjustedContentInset.top
            )
        }

        /// Equivalent of `scrollTo(id, anchor: .center)` for the anchor view,
        /// clamped to the scrollable range like the SwiftUI proxy does.
        private func centeredOffset(for anchor: UIView, in scrollView: UIScrollView) -> CGPoint {
            let rect = scrollView.convert(anchor.bounds, from: anchor)
            let viewportHeight = scrollView.bounds.height
            let minY = -scrollView.adjustedContentInset.top
            let maxY = max(
                minY,
                scrollView.contentSize.height
                    + scrollView.adjustedContentInset.bottom
                    - viewportHeight
            )
            let centered = rect.midY - viewportHeight / 2
            return CGPoint(
                x: scrollView.contentOffset.x,
                y: min(max(centered, minY), maxY)
            )
        }
    }

    let detail: ItemDetail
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
    @Namespace private var modeFocusNamespace
    @FocusState private var focusedAction: TVDetailAction?
    @State private var preferredAction: TVDetailAction = .play
    @FocusState private var showActionRowFocused: Bool
    @FocusState private var focusedModeId: String?
    /// The hero's episode tab of a multi-episode video; see `heroParts`.
    @State private var selectedHeroPartId: String?
    @FocusState private var focusedHeroPartId: String?
    @State private var userNavigated = false
    @State private var hierarchyRetryTask: Task<Void, Never>?
    @State private var isUpdatingWatched = false
    @State private var watchedUpdateFailed = false
    @State private var watchedNotice: PersonalStateNotice?
    @State private var primaryFocusRegion: PrimaryFocusRegion = .outside
    @State private var supportingRailFocusRequest = 0
    @State private var supportingRailFocusGeneration = 0
    /// The rail that led the supporting sections when the last handoff was
    /// requested. Only it receives `supportingRailFocusRequest`, so a rail
    /// that starts or stops leading later (the collections row loading or
    /// going away) never takes focus on its own.
    @State private var supportingRailHandoffTarget: SupportingRail?
    @State private var modeActivationTask: Task<Void, Never>?
    @State private var modeFocusAppearanceTask: Task<Void, Never>?
    @State private var presentedFocusedModeId: String?
    @State private var hasPositionedModeRow = false
    @State private var seasonSelection = SeriesSeasonSelection()
    @State private var episodeScrollTarget: String?
    @State private var episodeScrollRequest = 0
    @State private var pageScrollCoordinator = PageScrollCoordinator()
    @State private var uiCustomization = UICustomizationPreferences.shared
    @State private var shuffleLauncher = ShuffleLauncher()
    /// True while the star button edits; the season row, episodes and the
    /// rest of the page are disabled meanwhile.
    @State private var isRatingEditing = false
    @State private var collectionsModel: AddToCollectionModel?
    @ObservedObject private var profilePrefsStore = ProfilePrefsStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale

    private let noSeasonModeId = "series-season-none"
    private let heroScrollId = "series-hero"

    var body: some View {
        TVDetailPageSurface(backdropURL: detail.backdropUrl) {
            ScrollViewReader { scrollProxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        heroView
                            .id(heroScrollId)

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
                    .background {
                        TVDetailScrollViewResolver { scrollView in
                            pageScrollCoordinator.attach(scrollView)
                        }
                    }
                }
                .ignoresSafeArea()
                .focusScope(detailFocusNamespace)
                .defaultFocus($focusedAction, preferredAction, priority: .userInitiated)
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
                .detailFocusScroll(
                    proxy: scrollProxy,
                    actionRowFocused: showActionRowFocused,
                    heroId: heroScrollId
                )
                .tvActionPopoverHost()
            }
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
                  let scrollView = pageScrollCoordinator.scrollView else { return }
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
            modeActivationTask?.cancel()
            modeActivationTask = nil
            modeFocusAppearanceTask?.cancel()
            modeFocusAppearanceTask = nil
            presentedFocusedModeId = nil
            seasonSelection.cancel()
            pageScrollCoordinator.detach()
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
            // Deliberately never switch to episode artwork. The series image
            // remains a stable visual anchor while episode details change.
            backdropUrl: detail.backdropUrl,
            backdropThumbhash: detail.backdropThumbhash,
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
            showsPlaybackSummary: isLoadingEpisodes || playbackEpisode != nil,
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
        guard let parts = heroParts, let selected = heroSelectedPart else { return nil }
        return TVHeroEpisodePartTabs(
            parts: parts,
            selectedId: selected.contentId,
            focusedId: $focusedHeroPartId,
            // Focus can land on a tab without a remote move (the focus
            // engine's own choice), so selecting one does not count as the
            // user navigating; the page's directional-move observer records
            // real moves and keeps Play's initial focus intact otherwise.
            onSelect: { id in
                selectedHeroPartId = id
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
        let season = AppLanguage.string(
            episode.seasonNumber == 0 ? .detailSpecials : .detailSeason(LocaleFormat.integer(episode.seasonNumber)),
            locale: locale
        )
        return [season, AppLanguage.string(.detailEpisode(LocaleFormat.integer(episode.episodeNumber, locale: locale)), locale: locale)]
    }

    private var heroFactsLine: [TVHeroFactToken] {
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
        guard displayedEpisode != nil else {
            return detail.displayRatings
        }
        return (matchingCatalogDetail ?? matchingPlaybackDetail)?.displayRatings ?? []
    }

    // MARK: - Show mode actions

    private var showActionRow: some View {
        TVDetailActionRow(
            playTitle: playbackEpisode.map(showPlayTitle(for:)),
            playSubtitle: nil,
            onPlay: {
                userNavigated = true
                guard let episode = playbackEpisode else { return }
                onPlayEpisode(episode.contentId, selectedFileId(for: episode), false)
            },
            onStartOver: playbackEpisode?.userData?.isInProgress == true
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
            focusedAction: $focusedAction,
            preferredAction: $preferredAction,
            rowFocused: $showActionRowFocused,
            stabilizesFocusMotion: true,
            primaryButtonWidth: 340,
            isPlaybackLoading: isLoadingEpisodes && playbackEpisode == nil,
            allowsInitialPlayFocus: !userNavigated,
            tracksInitialFocusNavigation: true,
            rating: ratingInput,
            isRatingEditing: $isRatingEditing,
            playbackSelectors: { focusedAction in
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
                    focusedAction: focusedAction
                )
            },
            moreMenu: { moreMenu }
        )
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
        VStack(alignment: .leading, spacing: 14) {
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
                modeRow
            }
            episodeBody
            if let hierarchyError, !episodeWindow.episodes.isEmpty {
                HStack {
                    Text(hierarchyError)
                    Button(.commonRetry, action: retryHierarchy)
                }
                .font(.system(size: 18))
            }
            if carouselLoadFailed {
                Text(.detailEpisodesLoadMoreFailed)
                    .font(.system(size: 18))
                    .foregroundStyle(Color.siloSecondaryText)
            }
        }
    }

    private var modeRow: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(SeriesEpisodeWindow.orderedSeasons(seasons)) { season in
                        TVSeriesModeTab(
                            title: seasonLabel(season),
                            isSelected: selectedModeId == season.id,
                            rendersFocusedAppearance: presentedFocusedModeId == season.id,
                            action: {
                                userNavigated = true
                                activateSeason(season)
                            }
                        )
                        .id(season.id)
                        .focused($focusedModeId, equals: season.id)
                        .contextMenu {
                            Button {
                                setSeasonWatched(season)
                            } label: {
                                Label(
                                    season.userData?.played == true
                                        ? LocalizedStringResource.detailMoreMarkSeasonUnwatched
                                        : .detailMoreMarkSeasonWatched,
                                    systemImage: season.userData?.played == true ? "checkmark.circle.fill" : "checkmark.circle"
                                )
                            }
                            .disabled(isUpdatingWatched || season.episodeCount == 0)
                        }
                        // The episode row is entered natively and lands on its
                        // anchored card. Only a row with nothing focusable
                        // (still loading, or empty) needs Down handed on to
                        // the supporting rails below the locked viewport.
                        .onMoveCommand { direction in
                            guard direction == .down,
                                  episodeWindow.episodes.isEmpty,
                                  hierarchyError == nil else { return }
                            focusSupportingRail()
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollClipDisabled()
            .focusScope(modeFocusNamespace)
            .focusSection()
            .defaultFocus(
                $focusedModeId,
                selectedModeId,
                priority: .userInitiated
            )
            .onAppear {
                guard selectedSeason != nil else { return }
                proxy.scrollTo(selectedModeId, anchor: .center)
                hasPositionedModeRow = true
            }
            .onChange(of: selectedModeId) { _, newId in
                // A click activates immediately, before the focus-paint dwell
                // finishes. Promote that one focused tab without allowing an
                // independently cached highlight to survive on the old tab.
                if focusedModeId == newId {
                    modeFocusAppearanceTask?.cancel()
                    modeFocusAppearanceTask = nil
                    presentedFocusedModeId = newId
                }
                guard selectedSeason != nil else { return }
                if hasPositionedModeRow {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: SiloTheme.fastDuration)) {
                        proxy.scrollTo(newId, anchor: .center)
                    }
                } else {
                    proxy.scrollTo(newId, anchor: .center)
                    hasPositionedModeRow = true
                }
            }
            .onChange(of: focusedModeId) { _, focusedId in
                updateModeFocusAppearance(for: focusedId)
                guard let focusedId else {
                    modeActivationTask?.cancel()
                    modeActivationTask = nil
                    if primaryFocusRegion == .mode {
                        primaryFocusRegion = .outside
                        pageScrollCoordinator.releasePrimary()
                    }
                    return
                }
                let previousRegion = primaryFocusRegion
                primaryFocusRegion = .mode
                if previousRegion == .outside || previousRegion == .supporting {
                    pageScrollCoordinator.enterPrimary(
                        animated: true,
                        reduceMotion: reduceMotion
                    )
                } else if previousRegion != .mode {
                    pageScrollCoordinator.enterPrimary(
                        animated: false,
                        reduceMotion: reduceMotion
                    )
                }
                scheduleModeActivation(for: focusedId)
            }
        }
    }

    /// Own the row's focus paint in one place so rapid lateral input can show
    /// at most one white pill. The short dwell still filters the sub-frame
    /// focus offer produced by a downward gesture into the episode rail.
    private func updateModeFocusAppearance(for modeId: String?) {
        modeFocusAppearanceTask?.cancel()
        modeFocusAppearanceTask = nil
        presentedFocusedModeId = nil

        guard let modeId else { return }
        if modeId == selectedModeId {
            presentedFocusedModeId = modeId
            return
        }

        modeFocusAppearanceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled, focusedModeId == modeId else { return }
            presentedFocusedModeId = modeId
            modeFocusAppearanceTask = nil
        }
    }

    /// The season pill stays selected while the hero shows series info, since
    /// the rail below still lists that season's episodes.
    private var selectedModeId: String {
        selectedSeason?.id ?? noSeasonModeId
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

    private func activateSeason(_ season: Season) {
        modeActivationTask?.cancel()
        modeActivationTask = nil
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
        modeActivationTask?.cancel()
        modeActivationTask = nil
        guard modeId != (seasonSelection.latestSeasonId ?? selectedModeId) else { return }

        modeActivationTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled,
                  focusedModeId == modeId else { return }

            if let season = seasons.first(where: { $0.id == modeId }) {
                activateSeason(season)
            }
        }
    }

    /// One lazy native focus row spans the loaded season window. Season
    /// chips scroll this row rather than mounting a second horizontal pager.
    @ViewBuilder
    private var episodeBody: some View {
        let carouselEpisodes = episodeWindow.episodes
        if let hierarchyError, carouselEpisodes.isEmpty {
            VStack(alignment: .leading, spacing: 18) {
                Text(hierarchyError)
                    .font(.system(size: 22))
                Button(.commonRetry, action: retryHierarchy)
            }
            .frame(maxWidth: .infinity, minHeight: episodeRailReservedHeight, alignment: .topLeading)
            .focusSection()
        } else if isLoadingEpisodes && carouselEpisodes.isEmpty {
            TVEpisodeRailPlaceholder(
                cardWidth: SiloTheme.thumbnailCardWidth
                    * uiCustomization.cardPresentation.posterSize.scale,
                cardHeightRatio: SiloTheme.thumbnailCardHeight / SiloTheme.thumbnailCardWidth,
                cardSpacing: 40
            )
            .frame(height: episodeRailReservedHeight)
        } else if carouselEpisodes.isEmpty {
            Text(.detailEpisodesEmpty)
                .font(.system(size: 22))
                .foregroundStyle(Color.siloSecondaryText)
                .frame(maxWidth: .infinity, minHeight: episodeRailReservedHeight, alignment: .topLeading)
        } else {
            TVEpisodeRail(
                episodes: carouselEpisodes,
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
                isSelectingSeason: primaryFocusRegion == .mode,
                onRequestPrevious: episodeWindow.previousSeason == nil ? nil : onLoadMoreEpisodes,
                onRequestNext: episodeWindow.nextSeason == nil ? nil : onLoadMoreEpisodes
            )
            .padding(.trailing, -TVDetailLayout.horizontalInset)
        }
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
        pageScrollCoordinator.releasePrimary()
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
            pageScrollCoordinator.enterPrimary(
                animated: false,
                reduceMotion: reduceMotion
            )
        case .outside, .supporting:
            pageScrollCoordinator.enterPrimary(
                animated: true,
                reduceMotion: reduceMotion
            )
        case .episodes:
            break
        }

        guard activeEpisodeContentId != contentId else { return }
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
        guard let selectedSeason,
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
                if let episode = displayedEpisode {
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
                if let selectedSeason {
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
                if WatchPartyEntry.isAvailable, let episode = displayedEpisode {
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
                if onTranslateDescription != nil {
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
                    toggleDisplayedEpisodeWatched()
                case .watched:
                    if let selectedSeason { setSeasonWatched(selectedSeason) }
                case .seriesWatched:
                    toggleSeriesWatched()
                case .watchParty:
                    if let episode = displayedEpisode {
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
            pageScrollCoordinator.revealSupporting(reduceMotion: reduceMotion)
        } else {
            pageScrollCoordinator.releasePrimary()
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
            .background {
                if leadsSupportingRails(.collections) {
                    TVSeriesAnchorResolver { pageScrollCoordinator.supportingAnchorView = $0 }
                }
            }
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
        .background {
            if leadsSupportingRails(.similar) {
                TVSeriesAnchorResolver { pageScrollCoordinator.supportingAnchorView = $0 }
            }
        }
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
        .background {
            if leadsSupportingRails(.trailers) {
                TVSeriesAnchorResolver { pageScrollCoordinator.supportingAnchorView = $0 }
            }
        }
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
        .background {
            TVSeriesAnchorResolver { pageScrollCoordinator.supportingAnchorView = $0 }
        }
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

/// Invisible marker laid out behind a page section. Its UIView frame is what
/// the page coordinator converts into scroll content space to center that
/// section without going through the SwiftUI scroll proxy.
private struct TVSeriesAnchorResolver: UIViewRepresentable {
    let onResolve: (UIView) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        onResolve(view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        onResolve(uiView)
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
    let focusedId: FocusState<String?>.Binding
    let onSelect: (String) -> Void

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
                            rendersFocusedAppearance: focusedId.wrappedValue == part.contentId,
                            fontSize: 20,
                            height: 38,
                            action: { onSelect(part.contentId) }
                        )
                        .id(part.contentId)
                        .focused(focusedId, equals: part.contentId)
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
            .defaultFocus(focusedId, selectedId, priority: .userInitiated)
            .onAppear {
                proxy.scrollTo(selectedId, anchor: .center)
            }
            .onChange(of: selectedId) { _, id in
                withAnimation(reduceMotion ? nil : .easeOut(duration: SiloTheme.fastDuration)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
            .onChange(of: focusedId.wrappedValue) { _, id in
                guard let id, parts.contains(where: { $0.contentId == id }) else { return }
                onSelect(id)
            }
        }
    }
}
#endif
