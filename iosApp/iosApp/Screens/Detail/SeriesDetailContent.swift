#if !os(tvOS)
import SwiftUI

/// Phone series detail screen. Cinematic backdrop hero up top, then a
/// scrollable body of season chips + episode rail, cast, "About", and
/// the Details key/value list.
///
/// Mirrors `TVSeriesDetailView` semantically — same hero metadata, same
/// next-up Play action, same horizontal episode rail — sized for touch.
struct SeriesDetailContent<BelowOverview: View>: View {
    let detail: ItemDetail
    /// The library the page shows the series in, if it was opened from one.
    var libraryId: Int? = nil
    let isFavorite: Bool
    let inWatchlist: Bool
    let isWatched: Bool
    /// The collections holding the series; nil draws no row.
    let itemCollections: CatalogItemCollections?
    let seasons: [Season]
    let selectedSeason: Season?
    /// The season the page opened on; a selection stranded outside every
    /// season list returns to it.
    let openingSeasonNumber: Int?
    let episodes: [EpisodeListItem]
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
    let nextUpWatchDetail: WatchDetail?
    /// The viewer picked Auto for this episode, so `nextUpWatchDetail`'s
    /// effective subtitle settings no longer describe what Auto plays.
    let nextUpSubtitleOverrideCleared: Bool
    let isLoadingSelectedEpisodePlayback: Bool
    let selectedEpisodeContentId: String?
    let onSelectSeason: (Season) -> Void
    /// `resumePosition` is the point the user was offered (nil for a
    /// restart or an episode without progress).
    /// `watchState` is the watch state the position came from; Play
    /// resolves the episode's file from it.
    let onPlayEpisode: (
        _ contentId: String, _ fileId: Int?, _ startFromBeginning: Bool, _ resumePosition: Double?,
        _ watchState: LeafItemUserData?
    ) -> Void
    /// Reads the episode's current watch state from the server, so the
    /// resume prompt never offers a position another device has moved past.
    let refreshResumeState: (_ contentId: String) async -> DetailResumeState
    let onEpisodeTap: (String) -> Void
    let onSelectNextUpVersion: (Int?) -> Void
    let onSelectNextUpEdition: (String) -> Void
    let onSelectNextUpAudioTrack: (Int?) -> Void
    let onSelectNextUpSubtitleTrack: (Int?) -> Void
    let onToggleFavorite: () -> Void
    let onToggleWatchlist: () -> Void
    let onToggleWatched: () -> Void
    /// Nil hides Not interested: the server predates it.
    var isNotInterested: Bool? = nil
    var onToggleNotInterested: (() -> Void)? = nil
    let onSetSeasonWatched: (Season, Bool) async -> PersonalStateOutcome
    let onSetEpisodeWatched: (EpisodeListItem, Bool) async -> PersonalStateOutcome
    let onSetEpisodeFavorite: (String, Bool) async -> PersonalStateOutcome
    let onSetEpisodeWatchlist: (String, Bool) async -> PersonalStateOutcome
    let onPersonTap: (String) -> Void
    let onNavigateToItem: (String) -> Void
    /// Play a local extra from the trailers rail. Routed separately from
    /// `onPlayEpisode` because extras have no resume point.
    let onPlayExtra: (String) -> Void
    /// Kick off the manual "Find Trailers" fetch.
    let onFindTrailers: () -> Void
    /// Copy for the fetch status pill, straight from the coordinator. `nil`
    /// hides the pill.
    let trailerStatusMessage: String?
    /// True while the fetch is still requesting or polling.
    let isFindingTrailers: Bool
    /// Called once a terminal status message has been on screen long enough.
    let onTrailerStatusShown: () -> Void
    /// Reference-backed scroll state observed only by the small parallax and
    /// pinned-chrome views, keeping the native ScrollView's body stable.
    let scrollState: PhoneDetailScrollState
    /// `detail` is the tapped card's seed: it has no watch state or credits
    /// yet, so the series-level actions wait in their loading form. Seasons,
    /// episodes and Play come from their own requests and work meanwhile.
    var isProvisional = false
    /// The artwork the seed drew, kept on screen while `detail`'s loads.
    var seedArtwork: DetailSeedArtwork? = nil
    /// The viewer's own rating of the whole series, never an episode; nil
    /// draws no rating control.
    var ratingSlot: PhoneRatingSlot? = nil
    /// On-view description-translation affordance, built at the detail call
    /// site (which owns the view model) and rendered under the overview.
    @ViewBuilder let belowOverview: () -> BelowOverview

    #if os(iOS)
    @Environment(\.browseLibraryId) private var metadataLibrary
    #endif
    @Environment(\.locale) private var locale
    @Environment(AppRouter.self) private var router
    #if os(iOS)
    @Environment(\.detailUsesDuoLandscapeCanvas) private var usesDuoLandscapeCanvas
    @Environment(SiloControlClient.self) private var siloControl: SiloControlClient?
    @State private var catchMeUp = CatchMeUpPage()
    #endif
    /// The series download sheet, opened from the action row's Download
    /// control or the open Duo's More menu.
    @State private var isShowingSeriesDownload = false
    @State private var showsDownloadRestrictedReason = false
    @State private var shuffleLauncher = ShuffleLauncher()
    @State private var hierarchyRetryTask: Task<Void, Never>?
    private struct PendingResume {
        let episode: EpisodeListItem
        let position: Double
        let watchState: LeafItemUserData?
    }
    @State private var pendingResume: PendingResume?
    @State private var isShowingAddToCollection = false
    #if os(iOS)
    @State private var hasDeferredRefitForCollectionSheet = false
    @State private var hasDeferredRefitForDownloadSheet = false
    #endif
    /// The Play tap's in-flight watch-state read. A second tap replaces it.
    @State private var resumeLookupTask: Task<Void, Never>?
    @State private var isUpdatingWatched = false
    @State private var watchedUpdateFailed = false
    @State private var watchedNotice: PersonalStateNotice?
    /// Bumped when a season or episode watched change lands, so the success
    /// haptic confirms it after the context menu has closed.
    @State private var watchedAppliedCount = 0
    private struct PendingEpisodePlayRequest: Equatable {
        let seasonNumber: Int?
    }
    /// A tap can arrive before the first episode page finishes hydrating.
    /// Keep the primary control interactive from frame one and fulfill that
    /// intent as soon as the target episode is known.
    @State private var pendingEpisodePlayRequest: PendingEpisodePlayRequest?
    /// The viewer opened the Media Info section.
    @State private var showsMediaInfo = false
    /// Upcoming and missing episodes for the seasons visited.
    @State private var episodeGaps = EpisodeGapsStore()

    var body: some View {
        ScrollViewReader { page in
            PhoneDetailPage(
                backdropURL: detail.backdropUrl,
                backdropThumbhash: detail.backdropThumbhash,
                enablesArtworkGlass: true,
                fallbackBackdropURL: seedArtwork?.backdrop,
                scrollState: scrollState
            ) { pane in
                hero(pane: pane)
            } sidebarExtras: {
                playbackSelectors
            } belowOverview: {
                belowOverview()
            } belowFold: {
                belowFold
            }
            .environment(\.scrollToEpisodeStack) { id in page.scrollTo(id, anchor: .center) }
        }
        #if os(iOS)
        .environment(\.metadataSeries, detail)
        .environment(\.catchMeUpEpisode) { episode in
            guard catchMeUp.offers.offersOnCard(episode, opensSeries: episodes.opensSeries(episode, seasons: seasons)) else {
                return nil
            }
            return { openCatchMeUp(for: episode) }
        }
        .catchMeUpSheet(catchMeUp, title: catchMeUpTitle)
        #endif
        .environment(\.watchPartyEpisodePreview) { [detail, seasons] episode in
            WatchPartySelectedItem(previewing: episode, series: detail, seasons: seasons)
        }
        #if os(iOS)
        .toolbar {
            if usesDuoLandscapeCanvas {
                duoToolbarRail
            }
        }
        #endif
        .sheet(isPresented: $isShowingSeriesDownload, onDismiss: {
            #if os(iOS)
            if hasDeferredRefitForDownloadSheet {
                hasDeferredRefitForDownloadSheet = false
                router.itemDetailDeferredRefitCount = max(0, router.itemDetailDeferredRefitCount - 1)
            }
            router.refitItemDetail()
            #endif
        }) {
            seriesDownloadSheet(startsOnMonitor: false)
        }
        .downloadRestrictedReason(isPresented: $showsDownloadRestrictedReason)
        .siloResumePlaybackAlert(
            isPresented: Binding(
                get: { pendingResume != nil },
                set: { if !$0 { pendingResume = nil } }
            ),
            stoppedAt: resumeTimestamp
        ) {
            guard let pendingResume else { return }
            let episode = pendingResume.episode
            onPlayEpisode(
                episode.contentId, playbackFileId(for: episode), false, pendingResume.position,
                pendingResume.watchState
            )
        } onRestart: {
            guard let pendingResume else { return }
            let episode = pendingResume.episode
            onPlayEpisode(episode.contentId, playbackFileId(for: episode), true, nil, pendingResume.watchState)
        }
        .onDisappear {
            hierarchyRetryTask?.cancel()
            hierarchyRetryTask = nil
            resumeLookupTask?.cancel()
            resumeLookupTask = nil
            pendingEpisodePlayRequest = nil
            #if os(iOS)
            if hasDeferredRefitForCollectionSheet {
                hasDeferredRefitForCollectionSheet = false
                router.itemDetailDeferredRefitCount = max(0, router.itemDetailDeferredRefitCount - 1)
                if !isShowingAddToCollection {
                    router.refitItemDetail()
                }
            }
            isShowingAddToCollection = false
            if hasDeferredRefitForDownloadSheet {
                hasDeferredRefitForDownloadSheet = false
                router.itemDetailDeferredRefitCount = max(0, router.itemDetailDeferredRefitCount - 1)
                if !isShowingSeriesDownload {
                    router.refitItemDetail()
                }
            }
            isShowingSeriesDownload = false
            #endif
        }
        .sheet(isPresented: $isShowingAddToCollection, onDismiss: {
            #if os(iOS)
            if hasDeferredRefitForCollectionSheet {
                hasDeferredRefitForCollectionSheet = false
                router.itemDetailDeferredRefitCount = max(0, router.itemDetailDeferredRefitCount - 1)
            }
            router.refitItemDetail()
            #endif
        }) {
            IOSAddToCollectionSheet(contentId: detail.seriesId ?? detail.contentId, itemTitle: detail.title)
        }
        .onChange(of: hierarchyError) { _, error in
            if error != nil { pendingEpisodePlayRequest = nil }
        }
        .onChange(of: nextUpEpisode?.contentId) { _, contentID in
            guard hierarchyError == nil,
                  let request = pendingEpisodePlayRequest, contentID != nil,
                  let episode = nextUpEpisode else { return }
            if let requestedSeason = request.seasonNumber,
               episode.seasonNumber != requestedSeason {
                pendingEpisodePlayRequest = nil
                return
            }
            pendingEpisodePlayRequest = nil
            handlePlayTap(for: episode)
        }
        .onChange(of: isLoadingEpisodes) { _, isLoading in
            guard !isLoading, nextUpEpisode == nil else { return }
            pendingEpisodePlayRequest = nil
        }
        .sensoryFeedback(.success, trigger: watchedAppliedCount)
        .sensoryFeedback(.error, trigger: watchedUpdateFailed) { _, failed in failed }
        .alert(Text(.detailWatchedErrorTitle), isPresented: $watchedUpdateFailed) {
            Button(.detailWatchedErrorOk, role: .cancel) {}
        } message: {
            Text(.detailWatchedErrorBody)
        }
        .personalStateNoticeAlert($watchedNotice)
        .shuffleFailureAlert(shuffleLauncher)
    }

    // MARK: - Hero

    private func hero(pane: PhoneDetailHeroPane?) -> some View {
        PhoneDetailHero(
            title: detail.title,
            logoUrl: detail.logoUrl,
            posterUrl: detail.posterUrl,
            posterThumbhash: detail.posterThumbhash,
            backdropUrl: detail.backdropUrl,
            backdropThumbhash: detail.backdropThumbhash,
            eyebrow: DetailHeroMetadata.eyebrow(from: detail),
            sourceTokens: DetailHeroMetadata.seriesSourceTokens(from: detail),
            ratingChip: DetailHeroMetadata.contentRatingChip(from: detail),
            overview: detail.overview,
            factsLine: DetailHeroMetadata.seriesFactsLine(from: detail, seasons: seasons),
            // A card carries only some of the ratings row; it waits for the
            // detail rather than growing under the viewer.
            ratings: isProvisional ? [] : detail.displayRatings,
            creditText: DetailHeroMetadata.creditText(from: detail),
            overlayData: OverlayData.from(detail),
            enablesArtworkParallax: true,
            pane: pane,
            fallbackArtworkUrl: seedArtwork?.hero,
            fallbackPosterUrl: seedArtwork?.poster,
            // A card seed's rating is unknown until the detail loads.
            personalRating: isProvisional ? nil : ratingSlot,
            actions: {
                if pane == .duoCanvas {
                    duoCanvasActionStack
                } else {
                    actionStack
                }
            },
            // Match MovieDetailContent exactly through the playback controls:
            // Play/actions, show overview and credits, translation affordance,
            // then selectors. Seasons and episodes are the only series-only
            // extension and begin immediately after this shared hero.
            belowOverview: {
                if pane == .duoCanvas {
                    belowOverview()
                } else {
                    heroExtras
                }
            }
        )
    }

    @ViewBuilder
    private var duoCanvasActionStack: some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: 12) {
            // A season the library has none of has nothing to play, and
            // Play must not fall back to another season's episode.
            if !selectsUnavailableSeason {
                DuoCanvasPlayRow {
                    PhoneVideoPlayButton(title: playTitle, action: handlePrimaryPlayTap, fullWidth: false, progress: playProgress)
                        .disabled(!canPlay)
                } selectors: {
                    if isLoadingEpisodes || nextUpEpisode != nil {
                        PhonePlaybackSelectorPill(
                            selection: playbackSelection(for: effectiveNextUpVersion),
                            isLoading: isLoadingEpisodes || isLoadingSelectedEpisodePlayback
                                || (isProvisional && effectiveNextUpVersion == nil)
                        )
                    }
                }
            }

            autoDownloadBanner

            if let trailerStatusMessage {
                PhoneTrailerStatusPill(
                    message: trailerStatusMessage,
                    isFetching: isFindingTrailers,
                    onAutoDismiss: onTrailerStatusShown
                )
            }
        }
        .animation(.easeInOut(duration: 0.18), value: trailerStatusMessage)
        #else
        actionStack
        #endif
    }

    #if os(iOS)
    @ToolbarContentBuilder
    private var duoToolbarRail: some ToolbarContent {
        DetailDuoToolbarRail(
            scrollState: scrollState,
            playTitle: playTitle,
            offersPlay: !selectsUnavailableSeason,
            canPlay: canPlay,
            play: handlePrimaryPlayTap,
            ratingSlot: ratingSlot,
            toggles: actionToggles,
            isProvisional: isProvisional
        ) {
            if DownloadManager.shared.selectedAccess == .usable {
                Button(action: showSeriesDownload) {
                    Label(
                        .audiobookDetailDownload,
                        systemImage: isSeriesMonitored ? "arrow.down.circle.fill" : "arrow.down.to.line"
                    )
                }
            } else if DownloadManager.shared.selectedAccess == .restricted {
                Button { showsDownloadRestrictedReason = true } label: {
                    Label(.audiobookDetailDownload, systemImage: "arrow.down.to.line")
                }
            }
        } overflowItems: {
            overflowMenuItems
        }
    }
    #endif

    private var seriesId: String {
        detail.seriesId ?? detail.contentId
    }

    private var isSeriesMonitored: Bool {
        DownloadManager.shared.subscription(forSeriesId: seriesId)?.active == true
    }

    private func showSeriesDownload() {
        #if os(iOS)
        if !hasDeferredRefitForDownloadSheet {
            hasDeferredRefitForDownloadSheet = true
            router.itemDetailDeferredRefitCount += 1
        }
        #endif
        isShowingSeriesDownload = true
    }

    /// The TV that plays this page's episode now.
    private var playingOn: String? {
        #if os(iOS)
        siloControl?.targetName(playing: nextUpEpisode?.contentId)
        #else
        nil
        #endif
    }

    private var playProgress: Double? {
        guard let episode = nextUpEpisode, playingOn == nil else { return nil }
        return DetailPlayLabel.resumeFraction(
            episode.userData, shown: shownVersion(for: episode), in: nextUpVersions
        )
    }

    private var playTitle: String {
        if let playingOn { return AppLanguage.string(.castPlayingOn(playingOn), locale: locale) }
        return nextUpEpisode.map(playButtonLabel)
            ?? AppLanguage.string(isLoadingEpisodes ? .detailEpisodesLoading : .commonPlay, locale: locale)
    }

    /// Play stays live while episodes load; the tap waits for them. A
    /// season the library has none of offers no Play.
    private var canPlay: Bool {
        !selectsUnavailableSeason && (nextUpEpisode != nil || isLoadingEpisodes)
    }

    /// Shown while the series is auto-downloaded, under the actions.
    private var autoDownloadBanner: some View {
        AutoDownloadBanner(seriesId: seriesId) {
            seriesDownloadSheet(startsOnMonitor: true)
        }
    }

    private func seriesDownloadSheet(startsOnMonitor: Bool) -> some View {
        let watchDetail = matchingNextUpWatchDetail
        return SeriesDownloadSheet(
            seriesId: seriesId,
            seriesTitle: detail.title,
            seasons: seasons,
            selectedSeason: librarySelectedSeason,
            episode: nextUpEpisode,
            episodeFileId: downloadEpisodeFileId,
            versions: watchDetail?.versions ?? [],
            selectedVersionFileId: matchingNextUpSelectedFileId,
            selectedEditionId: matchingNextUpEditionId,
            lastVersionFileId: watchDetail?.userData?.lastFileId,
            lastFileInProgress: watchDetail?.userData?.hasResumePoint ?? false,
            lastEditionKey: watchDetail?.userData?.lastEditionKey,
            variants: watchDetail?.playbackVariants,
            posterThumbhash: detail.posterThumbhash,
            episodeLabels: detail.episodeLabels,
            startsOnMonitor: startsOnMonitor
        )
    }

    /// Under the overview in one column. A split page places the two parts
    /// separately: selectors in the sidebar, the translation under the overview.
    private var heroExtras: some View {
        VStack(spacing: 14) {
            belowOverview()
            playbackSelectors
        }
    }

    /// Reserved while the selected season's episode loads, so the hero
    /// keeps its height. A season the library has none of has nothing to
    /// play, so nothing is reserved: an empty band would stand where the
    /// card was (the season pills keep their place, see
    /// `DetailScrollAnchor`).
    @ViewBuilder
    private var playbackSelectors: some View {
        if !selectsUnavailableSeason {
            playbackSelectorSlot
                .opacity(isLoadingEpisodes || nextUpEpisode != nil ? 1 : 0)
                .accessibilityHidden(!isLoadingEpisodes && nextUpEpisode == nil)
        }
    }

    private var actionToggles: [DetailActionToggle] {
        [
            .favorite(isFavorite, action: onToggleFavorite),
            .watchlist(inWatchlist, action: onToggleWatchlist),
            DetailActionToggle(
                title: .detailWatched,
                spokenAction: isNextUpEpisodeWatched ? .detailMoreMarkEpisodeUnwatched : .detailMoreMarkEpisodeWatched,
                systemImage: "checkmark.circle",
                isOn: isNextUpEpisodeWatched,
                isDisabled: isUpdatingWatched || nextUpEpisode == nil,
                action: toggleNextUpEpisodeWatched
            ),
        ]
    }

    @ViewBuilder
    private var actionStack: some View {
        VStack(spacing: 14) {
            // A season the library has none of has nothing to play, and
            // Play must not fall back to another season's episode.
            if !selectsUnavailableSeason {
                PhoneVideoPlayButton(title: playTitle, action: handlePrimaryPlayTap, progress: playProgress)
                    .disabled(!canPlay)
            }

            PhoneLabeledActionRow(toggles: actionToggles) {
                if DownloadManager.shared.selectedAccess == .usable {
                    SeriesDownloadButton(isMonitored: isSeriesMonitored, action: showSeriesDownload)
                } else if DownloadManager.shared.selectedAccess == .restricted {
                    DownloadUnavailableButton()
                } else if DownloadManager.shared.showsDownloads {
                    DownloadUnavailableButton().disabled(true)
                }
                PhoneLabeledMenu(label: AppLanguage.string(.detailMore, locale: locale)) {
                    overflowMenuItems
                }
            }
            // More marks the series watched from its watch state and finds
            // trailers against its trailer list, neither of which a seed has;
            // the seed's favorite and watchlist flags are the card's.
            .disabled(isProvisional)

            autoDownloadBanner

            if let trailerStatusMessage {
                PhoneTrailerStatusPill(
                    message: trailerStatusMessage,
                    isFetching: isFindingTrailers,
                    onAutoDismiss: onTrailerStatusShown
                )
            }

        }
        .frame(maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.18), value: trailerStatusMessage)
    }

    private func playbackSelection(for version: FileVersion?) -> PhonePlaybackSelection {
        PhonePlaybackSelection(
            versions: nextUpVersions,
            variants: nextUpWatchDetail?.playbackVariants,
            currentVersion: version,
            selectedVersionFileId: selectedNextUpFileId,
            selectedAudioTrackIndex: selectedNextUpAudioTrackIndex,
            selectedSubtitleTrackIndex: selectedNextUpSubtitleTrackIndex,
            previewsAutoSubtitle: nextUpWatchDetail != nil && !nextUpSubtitleOverrideCleared,
            subtitleLanguage: nextUpWatchDetail?.effectiveSubtitleLanguage,
            subtitleMode: nextUpWatchDetail?.effectiveSubtitleMode,
            subtitleSignature: nextUpWatchDetail?.effectiveSubtitleTrackSignature,
            showForcedSubtitles: nextUpWatchDetail?.showsForcedSubtitles ?? true,
            onSelectVersion: onSelectNextUpVersion,
            onSelectEdition: onSelectNextUpEdition,
            onSelectAudioTrack: onSelectNextUpAudioTrack,
            onSelectSubtitleTrack: onSelectNextUpSubtitleTrack
        )
    }

    /// A fixed-height selector slot is the anchor that keeps the whole page
    /// still while a centered episode fetches its version/audio/subtitle data.
    /// Three 44pt rows are the normal selector footprint. The skeleton uses
    /// the identical card geometry, so neither the overview nor the episode
    /// carousel moves between loading and loaded states.
    private var playbackSelectorSlot: some View {
        ZStack(alignment: .top) {
            PhonePlaybackSelectorSkeleton()
                .opacity(isLoadingSelectedEpisodePlayback || effectiveNextUpVersion == nil ? 1 : 0)

            if let effectiveNextUpVersion {
                PhonePlaybackSelectorRow(selection: playbackSelection(for: effectiveNextUpVersion))
                    .opacity(isLoadingSelectedEpisodePlayback ? 0 : 1)
                    .allowsHitTesting(!isLoadingSelectedEpisodePlayback)
            }
        }
        .frame(minHeight: PhonePlaybackSelectorSkeleton.standardHeight, alignment: .top)
        .animation(
            .easeInOut(duration: 0.16),
            value: isLoadingSelectedEpisodePlayback
        )
        .accessibilityElement(children: isLoadingSelectedEpisodePlayback ? .ignore : .contain)
        .accessibilityLabel(Text(isLoadingSelectedEpisodePlayback
            ? LocalizedStringResource.detailPlaybackOptionsLoading
            : .detailPlaybackOptions))
    }

    /// Menu contents for the action row's named "More" entry.
    @ViewBuilder
    private var overflowMenuItems: some View {
        if canShuffleSeries {
            Button {
                shuffleLauncher.start(ShuffleScopeRequest(kind: .series, id: detail.seriesId ?? detail.contentId), router: router)
            } label: {
                Label(.detailMoreShuffleSeries, systemImage: "shuffle")
            }
            .disabled(shuffleLauncher.isStarting)
        }
        if let season = shuffleSeason {
            Button {
                shuffleLauncher.start(ShuffleScopeRequest(kind: .season, id: season.contentId), router: router)
            } label: {
                Label(.detailMoreShuffleSeason(season.displayName(locale: locale)), systemImage: "shuffle")
            }
            .disabled(shuffleLauncher.isStarting)
        }
        if canShuffleSeries || shuffleSeason != nil {
            Divider()
        }
        if !selectsUnavailableSeason, let episode = nextUpEpisode {
            WatchPartyMenuButton(contentId: episode.contentId, title: episode.title ?? "Episode", type: "episode", // i18n-ignore: watch-party payload title and type (D44)
                fileId: watchPartyFileId(for: episode), episode: episode)
            #if os(iOS)
            if hasMoreItemBeforeCatchMeUp { catchMeUpItem(for: episode) }
            #endif
        }
        if let selectedSeason, !selectsUnavailableSeason {
            Button {
                setSeasonWatched(selectedSeason, !(selectedSeason.userData?.played ?? false))
            } label: {
                Label(
                    selectedSeason.userData?.played == true
                        ? LocalizedStringResource.detailMoreMarkNamedSeasonUnwatched(selectedSeason.displayName(locale: locale))
                        : .detailMoreMarkNamedSeasonWatched(selectedSeason.displayName(locale: locale)),
                    systemImage: selectedSeason.userData?.played == true ? "circle" : "checkmark.circle"
                )
            }
            .disabled(isUpdatingWatched || selectedSeason.episodeCount == 0)
        }
        #if os(iOS)
        if !selectsUnavailableSeason, let episode = nextUpEpisode, !hasMoreItemBeforeCatchMeUp {
            catchMeUpItem(for: episode)
        }
        #endif
        Button(action: onToggleWatched) {
            Label(
                isWatched ? LocalizedStringResource.detailMoreMarkSeriesUnwatched : .detailMoreMarkSeriesWatched,
                systemImage: isWatched ? "circle" : "checkmark.circle"
            )
        }
        .disabled(isUpdatingWatched)
        Button {
            #if os(iOS)
            if !hasDeferredRefitForCollectionSheet {
                hasDeferredRefitForCollectionSheet = true
                router.itemDetailDeferredRefitCount += 1
            }
            #endif
            isShowingAddToCollection = true
        } label: {
            Label(.collectionsAddToMenuAction, systemImage: "folder.badge.plus")
        }
        Divider()
        Button(action: onFindTrailers) {
            Label(.detailMoreFindTrailers, systemImage: "film")
        }
        .disabled(isFindingTrailers)
        NotInterestedMenuButton(isNotInterested: isNotInterested, action: onToggleNotInterested)
        #if os(iOS)
        MetadataManageMenu(target: .from(detail: detail, libraryId: metadataLibrary),
                           season: selectsUnavailableSeason ? nil : selectedSeason,
                           episode: nextUpEpisode, detail: detail)
        #endif
    }

    #if os(iOS)
    // MARK: - Catch Me Up

    /// The episode Play starts, once the page knows which file that is.
    private var catchMeUpTitle: CatchMeUpOffers.Title? {
        guard !selectsUnavailableSeason, let episode = nextUpEpisode, matchingNextUpWatchDetail != nil else { return nil }
        return .init(catchMeUpSubject(for: episode), userData: episode.userData)
    }

    /// Catch Me Up is never the first row, so More keeps opening on the one it
    /// always had.
    private var hasMoreItemBeforeCatchMeUp: Bool {
        canShuffleSeries || shuffleSeason != nil || WatchPartyEntry.isAvailable
    }

    @ViewBuilder
    private func catchMeUpItem(for episode: EpisodeListItem) -> some View {
        if catchMeUp.offers.offersInMore(catchMeUpTitle) {
            CatchMeUpMenuButton { openCatchMeUp(for: episode) }
        }
    }

    private func catchMeUpSubject(for episode: EpisodeListItem) -> CatchMeUpSubject {
        var subject = CatchMeUpSubject(
            episode: episode, episodeLabels: detail.episodeLabels,
            // Another episode's card doesn't know its files: the server takes Play's.
            version: episode.contentId == nextUpEpisode?.contentId ? shownVersion(for: episode) : nil,
            versions: nextUpVersions
        )
        subject.isFileSettled = episode.contentId != nextUpEpisode?.contentId || matchingNextUpWatchDetail != nil
        return subject
    }

    private func openCatchMeUp(for episode: EpisodeListItem) {
        catchMeUp.open(catchMeUpSubject(for: episode)) { handlePlayTap(for: episode) }
    }
    #endif

    private var canShuffleSeries: Bool {
        ShuffleFeatureStore.shared.supports(.series)
            && ShuffleAvailability.hasEnoughToShuffle(playableCount: seasons.reduce(0) { $0 + $1.episodeCount })
    }

    /// The selected season, when it has at least two episodes with files.
    private var shuffleSeason: Season? {
        guard let selectedSeason, ShuffleFeatureStore.shared.supports(.season),
              !isLoadingEpisodes, !selectsUnavailableSeason else { return nil }
        let playable = episodes.filter {
            $0.seasonNumber == selectedSeason.seasonNumber && !($0.files ?? []).isEmpty
        }
        return ShuffleAvailability.hasEnoughToShuffle(playableCount: playable.count) ? selectedSeason : nil
    }

    private func handlePlayTap(for episode: EpisodeListItem) {
        resumeLookupTask?.cancel()
        resumeLookupTask = Task {
            let state = await refreshResumeState(episode.contentId)
            guard !Task.isCancelled else { return }
            resumeLookupTask = nil
            let watchState = state.userData(cached: episode.userData)
            // A position saved on another edition than the one shown isn't
            // offered: Play starts the shown one at 0.
            if let position = state.resumePosition(cached: episode.userData),
               DetailVersionSelection.savedPositionIsInEdition(
                   of: shownVersion(for: episode), in: nextUpVersions, userData: watchState
               ) {
                pendingResume = PendingResume(episode: episode, position: position, watchState: watchState)
            } else {
                onPlayEpisode(episode.contentId, playbackFileId(for: episode), false, nil, watchState)
            }
        }
    }

    private func handlePrimaryPlayTap() {
        #if os(iOS)
        if playingOn != nil {
            siloControl?.showRemoteControl()
            return
        }
        #endif
        guard let nextUpEpisode else {
            pendingEpisodePlayRequest = PendingEpisodePlayRequest(
                seasonNumber: selectedSeason?.seasonNumber
            )
            return
        }
        pendingEpisodePlayRequest = nil
        handlePlayTap(for: nextUpEpisode)
    }

    private func handleSeasonSelection(_ season: Season) {
        pendingEpisodePlayRequest = nil
        // A season picked explicitly, even the one on screen, starts folded.
        episodeGaps.resetUnfoldedRuns()
        onSelectSeason(season)
        // A tap on the season on screen retries a request-state read that failed.
        Task { await episodeGaps.retryRequestState(for: season.contentId) }
    }

    private func setSeasonWatched(_ season: Season, _ played: Bool) {
        guard !isUpdatingWatched else { return }
        isUpdatingWatched = true
        Task {
            defer { isUpdatingWatched = false }
            reportWatchedOutcome(await onSetSeasonWatched(season, played))
        }
    }

    private var isNextUpEpisodeWatched: Bool {
        nextUpEpisode?.userData?.played ?? false
    }

    /// The action row's Watched button targets the episode the page is on.
    /// Pin it as the selection first: otherwise marking the fallback next-up
    /// episode watched would move the page to the following unwatched one.
    /// Pin unconditionally, because `selectedEpisodeContentId` already
    /// reports the fallback episode when nothing is explicitly selected.
    private func toggleNextUpEpisodeWatched() {
        guard let episode = nextUpEpisode else { return }
        handleEpisodeSelection(episode.contentId)
        setEpisodeWatched(episode, !isNextUpEpisodeWatched)
    }

    private func setEpisodeWatched(_ episode: EpisodeListItem, _ played: Bool) {
        guard !isUpdatingWatched else { return }
        isUpdatingWatched = true
        Task {
            defer { isUpdatingWatched = false }
            reportWatchedOutcome(await onSetEpisodeWatched(episode, played))
        }
    }

    private func reportWatchedOutcome(_ outcome: PersonalStateOutcome) {
        switch outcome {
        case .applied: watchedAppliedCount += 1
        case .skipped: break
        // An update requirement uses the shared notice, which names the update
        // instead of asking the viewer to check the connection.
        case .failed(nil): watchedUpdateFailed = true
        case .failed, .held: watchedNotice = PersonalStateNotice(outcome)
        }
    }

    private func handleEpisodeSelection(_ contentId: String) {
        pendingEpisodePlayRequest = nil
        onEpisodeTap(contentId)
    }

    /// The selected season is not one of the library's: a missing or
    /// upcoming season, or one that left the library. Its rail is its gap
    /// cards alone and it offers nothing to play.
    private var selectsUnavailableSeason: Bool {
        EpisodeGapRules.selectsUnavailableSeason(library: seasons, selected: selectedSeason)
    }

    /// The selected season when the library has it: downloads never offer
    /// a missing or upcoming season, and fall back to the newest library one.
    private var librarySelectedSeason: Season? {
        selectsUnavailableSeason ? nil : selectedSeason
    }

    /// Where the selected fileless season's gap read stands; nil for a
    /// library season.
    private var filelessGapRead: EpisodeGapsStore.GapRead? {
        episodeGaps.filelessGapRead(library: seasons, selected: selectedSeason)
    }

    /// Next-up episode for the series Play button: prefer one in
    /// progress, then the first unwatched in the selected season,
    /// then fall back to the first episode we have.
    private var nextUpEpisode: EpisodeListItem? {
        if let selectedEpisodeContentId,
           let selected = episodes.row(for: selectedEpisodeContentId) {
            return selected
        }
        return episodes.preferredResumeEpisode()
    }

    /// "Resume S2·E5" when the tap offers to resume, else "Play S2·E5". The
    /// confirmation dialog still lets the user restart instead.
    private func playButtonLabel(for episode: EpisodeListItem) -> String {
        DetailPlayLabel.episode(
            episode, episodeLabels: detail.episodeLabels, shown: shownVersion(for: episode), in: nextUpVersions
        )
    }

    /// The file the page shows for `episode`, once its files have loaded.
    private func shownVersion(for episode: EpisodeListItem) -> FileVersion? {
        nextUpWatchDetail?.contentId == episode.contentId ? effectiveNextUpVersion : nil
    }

    private var resumeTimestamp: String {
        guard let pos = pendingResume?.position else { return "0:00" }
        return PlayerTimeFormatter.formatHMS(pos)
    }

    /// Version/audio/subtitle state belongs only to the currently selected
    /// episode. A centered Play tap on another card starts that episode using
    /// server defaults instead of leaking the selected episode's track ids.
    private func playbackFileId(for episode: EpisodeListItem) -> Int? {
        guard episode.contentId == nextUpEpisode?.contentId else { return nil }
        return selectedFileId(for: episode)
    }

    /// The file a party starts from: the one the page shows once the viewer
    /// picked an edition or a version for this episode, else the server's.
    private func watchPartyFileId(for episode: EpisodeListItem) -> Int? {
        if let pinned = playbackFileId(for: episode) { return pinned }
        guard selectedNextUpEditionId != nil,
              episode.contentId == nextUpEpisode?.contentId,
              nextUpWatchDetail?.contentId == episode.contentId else { return nil }
        return effectiveNextUpVersion?.fileId
    }

    private func selectedFileId(for episode: EpisodeListItem) -> Int? {
        guard let selectedNextUpFileId else {
            return nil
        }
        if let versions = nextUpWatchDetail?.versions, !versions.isEmpty {
            return versions.contains(where: { $0.fileId == selectedNextUpFileId })
                ? selectedNextUpFileId
                : nil
        }
        guard (episode.files ?? []).contains(where: { $0.fileId == selectedNextUpFileId }) else { return nil }
        return selectedNextUpFileId
    }

    /// The selected episode's watch detail, only once it matches
    /// `nextUpEpisode` so a previous episode's versions never leak across a
    /// selection change.
    private var matchingNextUpWatchDetail: WatchDetail? {
        guard let episode = nextUpEpisode,
              nextUpWatchDetail?.contentId == episode.contentId else { return nil }
        return nextUpWatchDetail
    }

    private var matchingNextUpEditionId: String? {
        matchingNextUpWatchDetail == nil ? nil : selectedNextUpEditionId
    }

    private var matchingNextUpSelectedFileId: Int? {
        guard let episode = nextUpEpisode else { return nil }
        return DownloadVersionOptions.validatedEpisodeFileId(
            selectedNextUpFileId,
            watchDetailVersions: matchingNextUpWatchDetail?.versions,
            episodeFiles: episode.files
        )
    }

    private var downloadEpisodeFileId: Int? {
        guard let episode = nextUpEpisode else { return nil }
        return matchingNextUpSelectedFileId ?? shownVersion(for: episode)?.fileId
    }

    private var nextUpVersions: [FileVersion] {
        nextUpWatchDetail?.versions ?? []
    }

    private var effectiveNextUpVersion: FileVersion? {
        DetailVersionSelection.displayVersion(
            versions: nextUpVersions,
            selectedFileId: selectedNextUpFileId,
            lastFileId: nextUpWatchDetail?.userData?.lastFileId,
            lastFileInProgress: nextUpWatchDetail?.userData?.hasResumePoint ?? false,
            preferredQualityId: PlayerSettings.shared.connectionPreferredQuality,
            editionId: selectedNextUpEditionId,
            lastEditionKey: nextUpWatchDetail?.userData?.lastEditionKey,
            variants: nextUpWatchDetail?.playbackVariants
        )
    }

    // MARK: - Below the fold

    private var belowFold: some View {
        PhoneDetailBelowFold {
            episodesSection
            if let cast = detail.cast, !cast.isEmpty {
                castSection(cast: cast)
            }
            if let collections = ItemCollectionsRowContent(itemCollections) {
                PhoneItemCollectionsRow(content: collections)
            }
            trailersSection
            // A seed's facts are a partial list; show the detail's whole one.
            if !isProvisional {
                detailsSection
                    .padding(.horizontal, SiloTheme.safePadding)
            }
            similarSection
            PhoneMediaInfoSection(
                version: mediaInfoVersion, episode: nextUpEpisode, episodeLabels: detail.episodeLabels,
                isExpanded: $showsMediaInfo
            )
        }
    }

    /// The selected episode's version, once its watch detail has arrived.
    /// For a moment after the selection moves, the page still holds the
    /// previous episode's.
    private var mediaInfoVersion: FileVersion? {
        guard nextUpWatchDetail?.contentId == nextUpEpisode?.contentId else { return nil }
        return effectiveNextUpVersion
    }

    // MARK: - Trailers & extras

    /// Hidden — header and all — when the series has neither remote videos
    /// nor local extras. The emptiness test lives here rather than only
    /// inside the rail so the surrounding VStack doesn't reserve a 36pt gap
    /// for a section that renders nothing.
    ///
    /// `allowRemote` is unconditionally true: iOS, iPadOS, and macOS hand
    /// remote trailers to the YouTube app through an external deep link.
    @ViewBuilder
    private var trailersSection: some View {
        let entries = TrailerRail.entries(
            videos: detail.videos,
            extras: detail.extras,
            allowRemote: true
        )
        if !entries.isEmpty {
            PhoneTrailersSection(entries: entries, onPlayExtra: onPlayExtra)
        }
    }

    private var similarSection: some View {
        // Header lives inside the rail so it disappears with the cards when
        // recommendations are disabled or empty.
        PhoneSimilarRail(
            contentId: detail.contentId,
            onSelect: onNavigateToItem
        )
    }

    // MARK: - Episodes

    @ViewBuilder
    private var episodesSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if seasons.isEmpty {
                HStack(spacing: 10) {
                    ForEach(0..<3) { _ in
                        RoundedRectangle(cornerRadius: 10)
                            .fill(.secondary.opacity(0.12))
                            .frame(width: 100, height: 36)
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, SiloTheme.safePadding)
                .opacity(isLoadingEpisodes ? 1 : 0)
                .accessibilityHidden(!isLoadingEpisodes)
                .accessibilityLabel(Text(.detailSeasonsLoading))
            } else {
                PhoneSeasonChips(
                    seasons: seasons,
                    selected: selectedSeason,
                    onSelect: handleSeasonSelection,
                    onSetWatched: setSeasonWatched,
                    isUpdatingWatched: isUpdatingWatched,
                    entries: episodeGaps.seasonPicker(seasons),
                    onToggleRun: { episodeGaps.toggleSeasonRun($0) }
                )
            }

            PhoneSectionHeader(
                title: episodeSectionTitle,
                trailingText: episodeCountSubtitle
            )
            .padding(.horizontal, SiloTheme.safePadding)

            ZStack(alignment: .topLeading) {
                PhoneEpisodeRailSkeleton()
                    .hidden()
                VStack(alignment: .leading, spacing: 14) {
                    if let hierarchyError {
                        HStack {
                            Text(hierarchyError)
                            Button(.commonRetry) {
                                pendingEpisodePlayRequest = nil
                                hierarchyRetryTask?.cancel()
                                hierarchyRetryTask = Task { await onRetryHierarchy() }
                            }
                        }
                        .padding(.horizontal, SiloTheme.safePadding)
                    }

                    if hierarchyError == nil && !isLoadingEpisodes && seasons.isEmpty {
                        Text(.detailEpisodesEmpty)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, SiloTheme.safePadding)
                    } else if filelessGapRead == .failed, let selectedSeason {
                        // The season's episodes could not be read: nothing
                        // was kept, and Retry reads them again.
                        HStack {
                            Text(.detailErrorLoadEpisodes)
                            Button(.commonRetry) {
                                // The read below runs only when the season
                                // changes, so this is the one read again.
                                Task {
                                    await episodeGaps.load(EpisodeGapsSeason(
                                        season: selectedSeason, series: detail, libraryId: libraryId
                                    ))
                                }
                            }
                        }
                        .padding(.horizontal, SiloTheme.safePadding)
                    } else if hierarchyError == nil || !episodes.isEmpty || selectsUnavailableSeason {
                        // A fileless season's rail is its gap cards, read
                        // apart from the library: a failed library refresh
                        // leaves them (and their loading state) in place.
                        let gapMerge = episodeGaps.merged(
                            episodes,
                            spoilers: EpisodeSpoilerPreferences.shared.gapCardSettings,
                            // Only while outside the library: a season that
                            // just gained a file loads its episodes instead.
                            selectedSeasonId: selectsUnavailableSeason ? selectedSeason?.contentId : nil
                        )
                        PhoneEpisodeCarousel(
                            episodes: gapMerge.items,
                            isLoading: isLoadingEpisodes || filelessGapRead == .loading,
                            onSelect: handleEpisodeSelection,
                            onPlay: { contentId in
                                guard let episode = episodes.first(where: {
                                    $0.contentId == contentId
                                }) else { return }
                                handlePlayTap(for: episode)
                            },
                            currentContentId: nextUpEpisode?.contentId,
                            episodeLabels: detail.episodeLabels,
                            selectsCenteredEpisode: true,
                            onSetWatched: setEpisodeWatched,
                            isUpdatingWatched: isUpdatingWatched,
                            favoriteStates: episodeFavoriteStates,
                            watchlistStates: episodeWatchlistStates,
                            onSetFavorite: onSetEpisodeFavorite,
                            onSetWatchlist: onSetEpisodeWatchlist,
                            gapEntries: gapMerge.entries,
                            gaps: episodeGaps
                        )
                        .episodeGapRequestErrorAlert(episodeGaps)
                        .onChange(of: selectedSeason?.contentId) { _, _ in
                            // The rail shows one season: a new one starts folded.
                            episodeGaps.resetUnfoldedRuns()
                        }
                        .onChange(of: episodes, initial: true) { _, episodes in
                            episodeGaps.listEpisodes(episodes)
                        }
                    }
                }
                // On the rail's container, which stays while a failed read
                // replaces the rail: coming back to a season whose read
                // failed reads it again, and Retry's read is the only one.
                // Day changes and returns to the app reach the store here too.
                .retriesEpisodeGapRequestState(episodeGaps, seasonId: selectedSeason?.contentId)
                .task(id: selectedSeason.map { EpisodeGapsSeason(season: $0, series: detail, libraryId: libraryId) }) {
                    guard let selectedSeason else { return }
                    await episodeGaps.load(EpisodeGapsSeason(season: selectedSeason, series: detail, libraryId: libraryId))
                }
            }
            // On a split page, the sections start high enough to show the
            // episode titles under the thumbnails.
            .splitPaneLeadEnd()
        }
        .task(id: detail.contentId) {
            // The series' missing and upcoming seasons, for the season picker.
            await episodeGaps.loadUnavailableSeasons(seriesId: detail.contentId, libraryId: libraryId)
        }
        .onChange(of: strandedSelectionFallback?.id, initial: true) { _, _ in
            // A selection no list holds (its season left the library, or
            // the settled list does not have it) returns to the season the
            // page opened on.
            guard let strandedSelectionFallback else { return }
            handleSeasonSelection(strandedSelectionFallback)
        }
    }

    private var strandedSelectionFallback: Season? {
        episodeGaps.strandedSelectionFallback(library: seasons, selected: selectedSeason, opening: openingSeasonNumber)
    }

    private var episodeSectionTitle: String {
        guard let selectedSeason else { return AppLanguage.string(.detailEpisodesTitle, locale: locale) }
        return AppLanguage.string(.detailSeasonEpisodes(selectedSeason.displayName(locale: locale)), locale: locale)
    }

    private var episodeCountSubtitle: String? {
        guard let count = selectedSeason?.episodeCount, count > 0 else { return nil }
        return AppLanguage.string(.detailEpisodeCount(count: count, LocaleFormat.integer(count, locale: locale)), locale: locale)
    }

    // MARK: - Cast

    @ViewBuilder
    private func castSection(cast: [CastMember]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            PhoneSectionHeader(title: AppLanguage.string(.detailCast, locale: locale))
                .padding(.horizontal, SiloTheme.safePadding)
            PhoneCastRail(cast: cast, onTap: onPersonTap)
        }
    }

    // MARK: - Details

    private var detailsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            PhoneSectionHeader(title: AppLanguage.string(.detailDetails, locale: locale))
            PhoneDetailFactsSection(detail: detail)
        }
    }
}
#endif
