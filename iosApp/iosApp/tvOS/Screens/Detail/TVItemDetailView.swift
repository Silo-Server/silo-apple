#if os(tvOS)
import SwiftUI
import os

/// Cinematic item-detail screen for tvOS. Replaces the shared
/// `MovieDetailContent` / `SeriesDetailContent` layouts on tvOS only; the
/// iOS / iPadOS targets continue to use those views verbatim.
///
/// The layout mirrors VidHub / Infuse / Plex: a full-width backdrop hero
/// with the title + key metadata + primary actions overlaid on the left,
/// then a scrollable body of horizontal rails below the fold.
struct TVItemDetailView: View {
    let contentId: String
    let libraryId: Int?
    let seed: TVItemDetailRouteSeed?
    let navigationContext: SeriesDetailContext?
    let onResolveSeries: ((SeriesDetailContext) -> Void)?

    @State private var viewModel: ItemDetailViewModel
    /// Season and episode routes resolve to their series, so this is the
    /// page theme music looks up the selected season's own set on.
    private var isSeriesPage: Bool { viewModel.detail.map { SiloMediaType.isSeries($0.type) } ?? false }
    @State private var hasStartedDetailLoad = false
    /// Set when the user explicitly resets subtitles to "Auto" this visit:
    /// the server override is cleared with a fire-and-forget DELETE, but the
    /// already-fetched detail still carries the old `effectiveSubtitle*`, so
    /// the selector must stop feeding it to the "Auto: …" preview.
    @State private var didClearSubtitleOverride = false
    @State private var didClearNextUpSubtitleOverride = false
    /// Counts Subtitles picks on the next-up episode, so a refresh that
    /// lands after one keeps it.
    @State private var nextUpSubtitlePickCount = 0
    /// The file the next-up episode's subtitle index was picked on.
    @State private var nextUpSubtitlePickFileId: Int?
    @State private var nextUpPlaybackDetail: ItemDetail?
    /// The next-up episode's catalog item. The hero reads its ratings when
    /// the playback details for that episode could not be loaded.
    @State private var nextUpCatalogDetail: ItemDetail?
    /// Series owns one in-place episode selection. `nil` means the series
    /// overview and its suggested next episode are active.
    @State private var activeSeriesEpisodeContentId: String?
    /// Bumped to move the episode row to `activeSeriesEpisodeContentId`
    /// after the player closes, including when the row holds focus.
    @State private var seriesEpisodeSelectionRequest = 0
    @State private var isPageVisible = false
    /// Set when this page starts playback, so it only acts on its own return.
    @State private var awaitsPlaybackReturn = false
    /// A Resume/Play press's in-flight watch-state read. A second press
    /// replaces it; leaving the page cancels it.
    @State private var resumeLookupTask: Task<Void, Never>?
    @State private var carouselLoadFailed = false
    @State private var carouselRetryGeneration = 0
    /// Whether remote YouTube trailers should be presented, probed once per
    /// page appearance. Real Apple TVs require the YouTube app because tvOS
    /// has no browser fallback. The simulator deliberately presents the
    /// cards so the full detail layout can be developed and verified even
    /// though it cannot install or launch the external YouTube app.
    @State private var allowRemoteTrailers = false
    @Environment(AppRouter.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    /// The trailer status and series errors are resolved from the models when
    /// read; reading the locale re-renders them after a language change.
    @Environment(\.locale) private var locale
    private static let focusLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "TVFocus"
    )

    init(contentId: String, libraryId: Int? = nil, seed: TVItemDetailRouteSeed? = nil, navigationContext: SeriesDetailContext? = nil, onResolveSeries: ((SeriesDetailContext) -> Void)? = nil) {
        self.contentId = contentId
        self.libraryId = libraryId
        self.seed = seed
        self.navigationContext = navigationContext
        self.onResolveSeries = onResolveSeries
        // Resolve the cached view model eagerly so the first `body`
        // evaluation can render cached content without a blank frame.
        _viewModel = State(initialValue: ItemDetailCache.shared.viewModel(for: contentId, libraryId: libraryId))
    }

    var body: some View {
        let _ = locale
        Group {
            // A resolved series entry shows the loading view until its task
            // seeds the season. Otherwise cached detail paints at once while
            // `.task` refreshes it.
            if !hasStartedDetailLoad, navigationContext?.seriesContentId == contentId {
                TVItemDetailLoadingView(seed: seed, isSeriesRoute: true)
            } else if let detail = viewModel.detail {
                content(for: detail)
            } else if let error = viewModel.error {
                ErrorView(state: error, onRetry: { Task { await viewModel.loadDetail(contentId: contentId) } })
            } else {
                TVItemDetailLoadingView(seed: seed)
            }
        }
        .siloBackground()
        .siloNavigationTitleDisplayMode(.inline)
        .siloNavigationBarBackgroundHidden()
        .descriptionTranslation(viewModel)
        .themeMusic(
            viewModel.detail?.themes,
            seasonContentId: isSeriesPage ? viewModel.themeSeasonContentId : nil,
            // A series page waits for its seasons, so a season that owns a
            // theme never opens on a burst of the series' one.
            isLoading: viewModel.detail == nil
                || (isSeriesPage && viewModel.seasons.isEmpty
                    && viewModel.isLoadingSeriesHierarchy)
        )
        .personalStateNoticeAlert($viewModel.personalStateNotice)
        .onAppear {
            isPageVisible = true
            Self.focusLogger.debug("itemDetail.appear contentId=\(contentId, privacy: .public) pathDepth=\(router.path.count, privacy: .public)")
            allowRemoteTrailers = TVTrailerLaunch.canDisplayRemoteCards()
            seedSubtitleOverrideIfNeeded()
            // Returning from the player (or an extra) resumes a poll that
            // `onDisappear` cancelled — without re-POSTing, since the server
            // already spent the item's weekly slot. Precedent:
            // `PersonDetailView.resumeMetadataRefreshIfNeeded`.
            viewModel.resumeTrailerFetchIfNeeded()
        }
        .onDisappear {
            isPageVisible = false
            resumeLookupTask?.cancel()
            resumeLookupTask = nil
            viewModel.cancelDetailLoading()
            Self.focusLogger.debug("itemDetail.disappear contentId=\(contentId, privacy: .public) pathDepth=\(router.path.count, privacy: .public)")
            viewModel.cancelDeferredEpisodePersonalListStateRefresh()
            // The coordinator's poll is not owned by `.task`, so it would
            // otherwise keep running (and retaining the view model) after
            // this route pops.
            viewModel.stopTrailerFetch()
            // A pop proves the user is navigating in-app, so any handoff
            // record is dead: if the YouTube launch had actually taken over
            // the screen, this page could not be popping. Without this, a
            // failed `open` (app deleted after the probe) leaves a live
            // record that would ghost-navigate a later cold launch. The
            // jetsam case this store exists for never pops, so it is
            // unaffected.
            TVTrailerReturnStore.shared.clear()
        }
        .onChange(of: scenePhase) { _, newPhase in
            // A warm return from the YouTube app lands here with the page
            // still alive — nothing to restore, so the handoff record must
            // not survive to be replayed on some later cold launch. Re-probe
            // YouTube as well because its installation can change while Silo
            // is suspended.
            if newPhase == .active {
                allowRemoteTrailers = TVTrailerLaunch.canDisplayRemoteCards()
                TVTrailerReturnStore.shared.clear()
            }
        }
        .task(id: contentId) {
            // Returning from the player restarts this task. Keep the episode
            // the page was showing instead of falling back to a stale guess.
            let isReturning = hasStartedDetailLoad
            let entryContext = !hasStartedDetailLoad
                && navigationContext?.seriesContentId == contentId
                ? navigationContext : nil
            didClearSubtitleOverride = false
            didClearNextUpSubtitleOverride = false
            nextUpPlaybackDetail = nil
            nextUpCatalogDetail = nil
            if !isReturning {
                activeSeriesEpisodeContentId = entryContext?.episodeContentId
                // An edition is picked per visit. The cached model keeps it
                // across a trip to the player, but a new visit opens on the
                // last-played cut again.
                preferredEditionId = nil
                preferredNextUpEditionId = nil
            }
            if let seasonNumber = entryContext?.seasonNumber {
                viewModel.prepareInitialSeriesSeason(
                    seasonNumber, seriesId: contentId
                )
            } else {
                if isReturning, let playback = takePlaybackReturn() {
                    await applySeriesPlaybackReturn(playback)
                }
                viewModel.initialResumeSeasonNumber = viewModel.reloadSeasonNumber
                    ?? viewModel.initialResumeSeasonNumber
            }
            hasStartedDetailLoad = true
            await viewModel.loadDetail(contentId: contentId)
            seedSubtitleOverrideIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .seriesPlaybackDidReturn)) { _ in
            // The player can finish tearing down after this page reappears.
            // While the page is hidden, its reappearing task applies the return.
            guard hasStartedDetailLoad, isPageVisible, let playback = takePlaybackReturn() else { return }
            Task { await applySeriesPlaybackReturn(playback) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .collectionItemsDidChange)) { _ in
            guard hasStartedDetailLoad else { return }
            viewModel.reloadItemCollections()
        }
    }

    // Selection state lives on the cached view model so a pushed player route
    // or a temporary navigation away from this item cannot discard it. These
    // nonmutating proxies keep the existing selector callbacks concise.
    private var preferredVersionFileId: Int? {
        get { viewModel.preferredVersionFileId }
        nonmutating set { viewModel.preferredVersionFileId = newValue }
    }

    private var preferredEditionId: String? {
        get { viewModel.preferredEditionId }
        nonmutating set { viewModel.preferredEditionId = newValue }
    }

    private var preferredNextUpEditionId: String? {
        get { viewModel.preferredNextUpEditionId }
        nonmutating set { viewModel.preferredNextUpEditionId = newValue }
    }

    private func takePlaybackReturn() -> SeriesPlaybackReturn? {
        guard awaitsPlaybackReturn,
              let playback = SeriesPlaybackReturnInbox.take(seriesContentId: contentId) else { return nil }
        awaitsPlaybackReturn = false
        return playback
    }

    /// Land on the episode after a finished one, or on the same episode after
    /// a partial watch, and move the episode row there with it.
    private func applySeriesPlaybackReturn(_ playback: SeriesPlaybackReturn) async {
        guard let episodeId = await viewModel.prepareSeriesPlaybackReturn(playback),
              !Task.isCancelled else { return }
        viewModel.activateLoadedSeriesEpisode(episodeId)
        activeSeriesEpisodeContentId = episodeId
        seriesEpisodeSelectionRequest &+= 1
    }

    private var preferredAudioTrackIndex: Int? {
        get { viewModel.preferredAudioTrackIndex }
        nonmutating set { viewModel.preferredAudioTrackIndex = newValue }
    }

    private var preferredSubtitleTrackIndex: Int? {
        get { viewModel.preferredSubtitleTrackIndex }
        nonmutating set { viewModel.preferredSubtitleTrackIndex = newValue }
    }

    private var preferredNextUpFileId: Int? {
        get { viewModel.preferredNextUpFileId }
        nonmutating set { viewModel.preferredNextUpFileId = newValue }
    }

    private var preferredNextUpAudioTrackIndex: Int? {
        get { viewModel.preferredNextUpAudioTrackIndex }
        nonmutating set { viewModel.preferredNextUpAudioTrackIndex = newValue }
    }

    private var preferredNextUpSubtitleTrackIndex: Int? {
        get { viewModel.preferredNextUpSubtitleTrackIndex }
        nonmutating set { viewModel.preferredNextUpSubtitleTrackIndex = newValue }
    }

    // MARK: - Trailers & extras

    /// Merged rail for the detail on screen. Remote entries are dropped
    /// when the YouTube app isn't available (see `allowRemoteTrailers`).
    private func trailerEntries(for detail: ItemDetail) -> [TrailerRailEntry] {
        TrailerRail.entries(
            videos: detail.videos,
            extras: detail.extras,
            allowRemote: allowRemoteTrailers
        )
    }

    /// Local extras go straight to the streaming path — they are ordinary
    /// watch targets with their own contentId, always from the beginning
    /// (nothing tracks resume position for an extra). Remote entries hand
    /// off to the YouTube app.
    private func playTrailer(_ entry: TrailerRailEntry) {
        switch entry {
        case .remote(let video):
            // Recorded before the deep link so a jetsam during the trailer
            // can restore this page on the next cold launch (see
            // `TVTrailerReturnStore`). tvOS cannot bring the user back from
            // YouTube; this is the fallback for when suspension doesn't
            // preserve the page either.
            TVTrailerReturnStore.shared.saveHandoff(contentId: contentId, libraryId: libraryId)
            TVTrailerLaunch.open(siteKey: video.siteKey) { didOpen in
                guard !didOpen else { return }
                TVTrailerReturnStore.shared.clear()
            }
        case .local(let extra):
            router.navigate(
                to: .player(
                    contentId: extra.contentId,
                    startFromBeginning: true,
                    resumePosition: nil,
                    libraryId: libraryId
                )
            )
        }
    }

    @ViewBuilder
    private func content(for detail: ItemDetail) -> some View {
        if detail.isAudiobook {
            TVAudiobookDetailView(
                detail: detail,
                libraryId: libraryId,
                isFavorite: viewModel.isFavorite,
                isFinished: viewModel.isWatched,
                onToggleFavorite: { Task { await viewModel.toggleFavorite() } },
                onToggleFinished: { Task { await viewModel.toggleWatched() } },
                onNavigateToItem: { id in
                    router.navigate(to: .itemDetail(contentId: id))
                }
            )
        } else if detail.type == "season" || detail.type == "episode" {
            SeriesDetailResolutionView(detail: detail, onResolve: onResolveSeries) {
                Task { await viewModel.loadDetail(contentId: contentId) }
            }
        } else if detail.type == "series" {
            TVSeriesDetailView(
                detail: detail,
                libraryId: libraryId,
                isFavorite: viewModel.isFavorite,
                inWatchlist: viewModel.inWatchlist,
                isSeriesWatched: viewModel.isWatched,
                isSeasonWatched: viewModel.selectedSeason?.userData?.played ?? false,
                itemCollections: viewModel.itemCollections,
                seasons: viewModel.seasons,
                selectedSeason: viewModel.selectedSeason,
                openingSeasonNumber: viewModel.openingSeasonNumber,
                episodes: viewModel.episodes,
                episodeWindow: viewModel.seriesEpisodeWindow,
                carouselLoadFailed: carouselLoadFailed,
                onLoadMoreEpisodes: {
                    // Retry only after a failure; focus reaching the boundary
                    // card already requests neighbours.
                    if carouselLoadFailed { carouselRetryGeneration &+= 1 }
                },
                activeEpisodeContentId: activeSeriesEpisodeContentId,
                episodeSelectionRequest: seriesEpisodeSelectionRequest,
                episodeFavoriteStates: viewModel.episodeFavoriteStates,
                episodeWatchlistStates: viewModel.episodeWatchlistStates,
                isLoadingEpisodes: viewModel.isLoadingSeriesHierarchy,
                hierarchyError: viewModel.seriesLoadErrorMessage,
                onRetryHierarchy: { await viewModel.retrySeriesHierarchy() },
                selectedNextUpFileId: preferredNextUpFileId,
                selectedNextUpEditionId: preferredNextUpEditionId,
                selectedNextUpAudioTrackIndex: preferredNextUpAudioTrackIndex,
                selectedNextUpSubtitleTrackIndex: preferredNextUpSubtitleTrackIndex,
                nextUpPlaybackDetail: nextUpPlaybackDetail,
                nextUpCatalogDetail: nextUpCatalogDetail,
                nextUpSubtitleOverrideCleared: didClearNextUpSubtitleOverride,
                trailerEntries: trailerEntries(for: detail),
                onSelectTrailer: playTrailer,
                onSelectSeason: { season in
                    activeSeriesEpisodeContentId = nil
                    await viewModel.selectSeason(season)
                    guard !Task.isCancelled,
                          viewModel.selectedSeason?.id == season.id,
                          let first = viewModel.episodes.first,
                          first.seasonNumber == season.seasonNumber else { return nil }
                    return first.contentId
                },
                onSetSeasonWatched: { season, played in
                    await viewModel.setSeasonWatched(season, played: played)
                },
                onActivateEpisode: { id in
                    if let id {
                        viewModel.activateLoadedSeriesEpisode(id)
                    }
                    activeSeriesEpisodeContentId = id
                },
                onSelectLoadedSeason: { viewModel.selectLoadedSeason($0) },
                onPlayEpisode: { id, fileId, startFromBeginning in
                    let episode = viewModel.seriesEpisodeWindow.episodes.first(where: { $0.contentId == id })
                    // Version and track picks are read at the press, not
                    // after the watch-state read.
                    let resolveStart = nextUpPlaybackStart(
                        pinnedFileId: fileId,
                        contentId: id,
                        startFromBeginning: startFromBeginning
                    )
                    playWithFreshResumePosition(
                        contentId: id,
                        startFromBeginning: startFromBeginning,
                        cached: episode?.userData
                    ) { resumePosition, watchState in
                        awaitsPlaybackReturn = true
                        SeriesPlaybackReturnInbox.discardPending()
                        let start = resolveStart(resumePosition, watchState)
                        if let playbackFileId = start.fileId {
                            router.navigate(
                                to: .playerWithFile(
                                    contentId: id,
                                    fileId: playbackFileId,
                                    // `fileId` is set only by a version picked for this episode.
                                    pinsVersion: fileId != nil,
                                    audioTrackIndex: start.audioTrackIndex,
                                    subtitleTrackIndex: start.subtitleTrackIndex,
                                    startFromBeginning: startFromBeginning,
                                    resumePosition: start.resumePosition,
                                    libraryId: libraryId
                                )
                            )
                        } else {
                            router.navigate(
                                to: .player(
                                    contentId: id,
                                    startFromBeginning: startFromBeginning,
                                    resumePosition: start.resumePosition,
                                    libraryId: libraryId
                                )
                            )
                        }
                    }
                },
                onSetEpisodeWatched: { id, played in
                    await viewModel.setEpisodeWatched(contentId: id, played: played)
                },
                onSetEpisodeFavorite: { id, isFavorite in
                    await viewModel.setEpisodeFavorite(contentId: id, isFavorite: isFavorite)
                },
                onSetEpisodeWatchlist: { id, inWatchlist in
                    await viewModel.setEpisodeWatchlist(contentId: id, inWatchlist: inWatchlist)
                },
                onSelectNextUpVersion: { selectNextUpVersion($0) },
                onSelectNextUpEdition: { selectNextUpEdition($0) },
                onSelectNextUpAudioTrack: { index in
                    preferredNextUpAudioTrackIndex = sanitizedAudioTrackIndex(
                        for: nextUpPlaybackDetail,
                        versionFileId: preferredNextUpFileId,
                        candidate: index
                    )
                    persistAudioSelection(
                        prefKey: prefKey(for: nextUpPlaybackDetail),
                        version: effectiveVersion(for: nextUpPlaybackDetail, versionFileId: preferredNextUpFileId),
                        requested: index,
                        sanitized: preferredNextUpAudioTrackIndex
                    )
                },
                onSelectNextUpSubtitleTrack: { index in
                    nextUpSubtitlePickCount &+= 1
                    nextUpSubtitlePickFileId = effectiveVersion(for: nextUpPlaybackDetail, versionFileId: preferredNextUpFileId)?.fileId
                    didClearNextUpSubtitleOverride = (index == nil)
                    viewModel.preferredNextUpSubtitleTrackWasManuallySelected = true
                    preferredNextUpSubtitleTrackIndex = sanitizedSubtitleTrackIndex(
                        for: nextUpPlaybackDetail,
                        versionFileId: preferredNextUpFileId,
                        candidate: index
                    )
                    persistSubtitleSelection(
                        prefKey: prefKey(for: nextUpPlaybackDetail),
                        version: effectiveVersion(for: nextUpPlaybackDetail, versionFileId: preferredNextUpFileId),
                        requested: index,
                        sanitized: preferredNextUpSubtitleTrackIndex
                    )
                },
                onToggleFavorite: { Task { await viewModel.toggleFavorite() } },
                onToggleWatchlist: { Task { await viewModel.toggleWatchlist() } },
                onToggleSeriesWatched: { await viewModel.toggleWatched() },
                isNotInterested: viewModel.isNotInterested,
                onToggleNotInterested: { Task { await viewModel.toggleNotInterested() } },
                onPersonTap: { personId in
                    if !personId.isEmpty {
                        router.navigate(to: .personDetail(personId: personId))
                    }
                },
                onNavigateToItem: { id in
                    router.openRelatedTitle(contentId: id)
                },
                synopsisStatus: viewModel.descriptionTranslationStatus,
                isTranslatingEpisodes: viewModel.isTranslatingSeasonEpisodes,
                onTranslateDescription: translateDescriptionAction,
                userRating: viewModel.userRating,
                canRate: viewModel.canRate,
                onSetRating: { score in Task { await viewModel.setRating(score) } }
            )
            // Each row's ID and its spanned episodes' IDs: a refresh can add
            // spanned episodes to a row without changing the row's ID, while
            // a watch-state refresh changes neither.
            .onChange(of: seriesEpisodeFoldKey, initial: true) { _, _ in
                selectFoldedEpisodeAnchor()
            }
            .onChange(of: activeSeriesEpisodeContentId) { _, _ in
                selectFoldedEpisodeAnchor()
            }
            .task(id: activeSeriesEpisodeContentId) {
                guard let id = activeSeriesEpisodeContentId else { return }
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                await viewModel.refreshSeriesEpisodePersonalLists(contentId: id)
            }
            .task(id: seriesNextUpEpisodeContentId(for: detail)) {
                await loadSeriesNextUpPlaybackDetail(for: detail)
            }
            // Library membership is in the ID: a selected season that gains
            // its first file (or loses its last) keeps its number, and its
            // neighbours must load (or their stale error clear) all the same.
            .task(
                id: "\(detail.contentId):\(viewModel.selectedSeason?.seasonNumber ?? -1):\(selectsUnavailableSeason):\(carouselRetryGeneration):\(viewModel.episodePagesRevision)",
                priority: .background
            ) {
                await prefetchAdjacentSeriesSeasons(for: detail)
            }
        } else {
            TVMovieDetailView(
                detail: detail,
                isFavorite: viewModel.isFavorite,
                inWatchlist: viewModel.inWatchlist,
                isWatched: viewModel.isWatched,
                boxSet: viewModel.boxSet,
                itemCollections: viewModel.itemCollections,
                selectedVersionFileId: preferredVersionFileId,
                selectedEditionId: preferredEditionId,
                selectedAudioTrackIndex: preferredAudioTrackIndex,
                selectedSubtitleTrackIndex: preferredSubtitleTrackIndex,
                subtitleOverrideCleared: didClearSubtitleOverride,
                trailerEntries: trailerEntries(for: detail),
                onSelectTrailer: playTrailer,
                onPlay: { startFromBeginning in
                    // Version and track picks are read at the press, not
                    // after the watch-state read.
                    let resolveStart = playbackStart(for: detail, startFromBeginning: startFromBeginning)
                    let pinsVersion = preferredVersionFileId != nil
                    playWithFreshResumePosition(
                        contentId: contentId,
                        startFromBeginning: startFromBeginning,
                        cached: detail.userData
                    ) { resumePosition, watchState in
                        let start = resolveStart(resumePosition, watchState)
                        if let fileId = start.fileId {
                            router.navigate(
                                to: .playerWithFile(
                                    contentId: contentId,
                                    fileId: fileId,
                                    pinsVersion: pinsVersion,
                                    audioTrackIndex: start.audioTrackIndex,
                                    subtitleTrackIndex: start.subtitleTrackIndex,
                                    startFromBeginning: startFromBeginning,
                                    resumePosition: start.resumePosition,
                                    libraryId: libraryId
                                )
                            )
                        } else {
                            router.navigate(
                                to: .player(
                                    contentId: contentId,
                                    startFromBeginning: startFromBeginning,
                                    resumePosition: start.resumePosition,
                                    libraryId: libraryId
                                )
                            )
                        }
                    }
                },
                onSelectVersion: { selectVersion($0, in: detail) },
                onSelectEdition: { selectEdition($0, in: detail) },
                onSelectAudioTrack: { index in
                    preferredAudioTrackIndex = sanitizedAudioTrackIndex(
                        for: detail,
                        versionFileId: preferredVersionFileId,
                        candidate: index
                    )
                    persistAudioSelection(
                        prefKey: prefKey(for: detail),
                        version: effectiveVersion(for: detail, versionFileId: preferredVersionFileId),
                        requested: index,
                        sanitized: preferredAudioTrackIndex
                    )
                },
                onSelectSubtitleTrack: { index in
                    didClearSubtitleOverride = (index == nil)
                    viewModel.preferredSubtitleTrackWasManuallySelected = true
                    preferredSubtitleTrackIndex = sanitizedSubtitleTrackIndex(
                        for: detail,
                        versionFileId: preferredVersionFileId,
                        candidate: index
                    )
                    persistSubtitleSelection(
                        prefKey: prefKey(for: detail),
                        version: effectiveVersion(for: detail, versionFileId: preferredVersionFileId),
                        requested: index,
                        sanitized: preferredSubtitleTrackIndex
                    )
                },
                onToggleFavorite: { Task { await viewModel.toggleFavorite() } },
                onToggleWatchlist: { Task { await viewModel.toggleWatchlist() } },
                onToggleWatched: { Task { await viewModel.toggleWatched() } },
                isNotInterested: viewModel.isNotInterested,
                onToggleNotInterested: { Task { await viewModel.toggleNotInterested() } },
                onPersonTap: { personId in
                    if !personId.isEmpty {
                        router.navigate(to: .personDetail(personId: personId))
                    }
                },
                onNavigateToItem: { id in
                    router.openRelatedTitle(contentId: id)
                },
                synopsisStatus: viewModel.descriptionTranslationStatus,
                onTranslateDescription: translateDescriptionAction,
                userRating: viewModel.userRating,
                canRate: viewModel.canRate,
                onSetRating: { score in Task { await viewModel.setRating(score) } }
            )
        }
    }

    /// The More menu's Translate Description, while the page offers it.
    private var translateDescriptionAction: (() -> Void)? {
        guard viewModel.offersDescriptionTranslation else { return nil }
        return { viewModel.translateDescriptions() }
    }

    /// The file and track picks Play sends: the file the page shows, for
    /// the watch state the resume position comes from. The page's picks
    /// are read now, at the press; the start resolves once that watch state
    /// is known. Only a Version pick pins the file (`pinsVersion`);
    /// otherwise the server may fall back to another file of the edition.
    private func playbackStart(
        for detail: ItemDetail,
        startFromBeginning: Bool
    ) -> (_ resumePosition: Double?, _ watchState: LeafItemUserData?) -> DetailVersionSelection.PageStart {
        pressStart(
            versions: detail.versions ?? [],
            variants: detail.playbackVariants,
            pinnedFileId: preferredVersionFileId,
            editionId: preferredEditionId,
            snapshot: detail.userData,
            startFromBeginning: startFromBeginning,
            audioTrackIndex: preferredAudioTrackIndex,
            subtitleTrackIndex: preferredSubtitleTrackIndex
        )
    }

    private func pressStart(
        versions: [FileVersion],
        variants: [PlaybackVariant]?,
        pinnedFileId: Int?,
        editionId: String?,
        snapshot: LeafItemUserData?,
        startFromBeginning: Bool,
        audioTrackIndex: Int?,
        subtitleTrackIndex: Int?
    ) -> (_ resumePosition: Double?, _ watchState: LeafItemUserData?) -> DetailVersionSelection.PageStart {
        let quality = PlayerSettings.shared.connectionPreferredQuality
        return { resumePosition, watchState in
            DetailVersionSelection.pageStart(
                versions: versions,
                pinnedFileId: pinnedFileId,
                editionId: editionId,
                shownWith: snapshot,
                startsWith: watchState,
                resumePosition: resumePosition,
                preferredQualityId: quality,
                startFromBeginning: startFromBeginning,
                audioTrackIndex: audioTrackIndex,
                subtitleTrackIndex: subtitleTrackIndex,
                variants: variants
            )
        }
    }

    private func selectVersion(_ fileId: Int?, in detail: ItemDetail) {
        let previous = effectiveVersion(for: detail, versionFileId: preferredVersionFileId)
        // A pin records its cut, so Auto stays there once the pin is cleared.
        if let fileId {
            preferredEditionId = PlaybackEditions.edition(forFileId: fileId, in: detail.versions ?? [])?.id
        }
        preferredVersionFileId = fileId
        preferredAudioTrackIndex = sanitizedAudioTrackIndex(
            for: detail,
            versionFileId: fileId,
            candidate: preferredAudioTrackIndex
        )
        carrySubtitle(in: detail, from: previous)
    }

    /// An Edition pick: Version returns to Auto in that edition. When that
    /// changes the file, the audio pick named a stream of the old file, so it
    /// goes, and the subtitle moves to the new file's matching track.
    private func selectEdition(_ id: String, in detail: ItemDetail) {
        let previous = effectiveVersion(for: detail, versionFileId: preferredVersionFileId)
        preferredEditionId = id
        preferredVersionFileId = nil
        guard effectiveVersion(for: detail, versionFileId: nil)?.fileId != previous?.fileId else { return }
        preferredAudioTrackIndex = nil
        carrySubtitle(in: detail, from: previous)
    }

    /// After a Version or Edition pick moved the page off `previous`: a
    /// subtitle index names a stream of that file, so it becomes the shown
    /// file's matching track.
    private func carrySubtitle(in detail: ItemDetail, from previous: FileVersion?) {
        preferredSubtitleTrackIndex = sanitizedSubtitleTrackIndex(
            for: detail,
            versionFileId: preferredVersionFileId,
            candidate: carriedSubtitleIndex(
                preferredSubtitleTrackIndex,
                in: detail,
                from: previous,
                to: effectiveVersion(for: detail, versionFileId: preferredVersionFileId),
                isManualPick: viewModel.preferredSubtitleTrackWasManuallySelected
            )
        )
    }

    /// `selectEdition` for the selected episode.
    private func selectNextUpEdition(_ id: String) {
        let previous = effectiveVersion(for: nextUpPlaybackDetail, versionFileId: preferredNextUpFileId)
        preferredNextUpEditionId = id
        preferredNextUpFileId = nil
        guard nextUpPlaybackDetail != nil,
              effectiveVersion(for: nextUpPlaybackDetail, versionFileId: nil)?.fileId != previous?.fileId else { return }
        preferredNextUpAudioTrackIndex = nil
        carryNextUpSubtitle(from: previous)
    }

    private func selectNextUpVersion(_ fileId: Int?) {
        let previous = effectiveVersion(for: nextUpPlaybackDetail, versionFileId: preferredNextUpFileId)
        if let fileId {
            preferredNextUpEditionId = PlaybackEditions.edition(forFileId: fileId, in: nextUpPlaybackDetail?.versions ?? [])?.id
        }
        preferredNextUpFileId = fileId
        preferredNextUpAudioTrackIndex = sanitizedAudioTrackIndex(
            for: nextUpPlaybackDetail,
            versionFileId: fileId,
            candidate: preferredNextUpAudioTrackIndex
        )
        carryNextUpSubtitle(from: previous)
    }

    /// `carrySubtitle` for the selected episode. A moved track no longer
    /// belongs to the file it was picked on, so a refresh reseeds it.
    private func carryNextUpSubtitle(from previous: FileVersion?) {
        nextUpSubtitlePickFileId = DetailPlaybackFormatting.subtitlePickFileAfterVersionPick(
            nextUpSubtitlePickFileId,
            index: preferredNextUpSubtitleTrackIndex,
            movingFrom: previous,
            to: effectiveVersion(for: nextUpPlaybackDetail, versionFileId: preferredNextUpFileId)
        )
        preferredNextUpSubtitleTrackIndex = sanitizedSubtitleTrackIndex(
            for: nextUpPlaybackDetail,
            versionFileId: preferredNextUpFileId,
            candidate: nextUpPlaybackDetail.flatMap {
                carriedSubtitleIndex(
                    preferredNextUpSubtitleTrackIndex,
                    in: $0,
                    from: previous,
                    to: effectiveVersion(for: $0, versionFileId: preferredNextUpFileId),
                    isManualPick: viewModel.preferredNextUpSubtitleTrackWasManuallySelected
                )
            }
        )
    }

    private func carriedSubtitleIndex(
        _ index: Int?,
        in detail: ItemDetail,
        from previous: FileVersion?,
        to next: FileVersion?,
        isManualPick: Bool
    ) -> Int? {
        DetailPlaybackFormatting.subtitleIndexAfterVersionPick(
            index,
            movingFrom: previous,
            to: next,
            isManualPick: isManualPick,
            signature: detail.effectiveSubtitleTrackSignature,
            mode: detail.effectiveSubtitleMode,
            showForced: detail.showsForcedSubtitles,
            usesDeviceSettings: PlayerSettings.shared.subtitleMatchesSystemAppearance
        )
    }

    /// Next-up analogue of `playbackStart(for:)`. When Series focus changes,
    /// reject any file choice still belonging to the previous episode so an
    /// immediate quick Play safely falls back to server/device defaults.
    /// `pinnedFileId` is a version picked for this episode.
    private func nextUpPlaybackStart(
        pinnedFileId: Int?,
        contentId: String,
        startFromBeginning: Bool
    ) -> (_ resumePosition: Double?, _ watchState: LeafItemUserData?) -> DetailVersionSelection.PageStart {
        guard let nextUpPlaybackDetail, nextUpPlaybackDetail.contentId == contentId else {
            return { resumePosition, _ in .unresolved(resumePosition: resumePosition) }
        }
        return pressStart(
            versions: nextUpPlaybackDetail.versions ?? [],
            variants: nextUpPlaybackDetail.playbackVariants,
            pinnedFileId: pinnedFileId ?? preferredNextUpFileId,
            editionId: preferredNextUpEditionId,
            snapshot: nextUpPlaybackDetail.userData,
            startFromBeginning: startFromBeginning,
            audioTrackIndex: preferredNextUpAudioTrackIndex,
            subtitleTrackIndex: preferredNextUpSubtitleTrackIndex
        )
    }

    /// Starts playback from the server's current position. The page's
    /// snapshot can be minutes old when another device kept playing, and an
    /// explicit resume position overrides the one the player would read, so
    /// a Resume/Play press re-reads the item's watch state first. The
    /// snapshot (`cached`) is used only when the server is known unreachable,
    /// errors, or takes longer than `DetailResumeState.defaultTimeout`.
    /// Start Over skips the read. `play` also gets the watch state the
    /// position came from, so the start file is resolved from it.
    private func playWithFreshResumePosition(
        contentId id: String,
        startFromBeginning: Bool,
        cached: LeafItemUserData?,
        play: @escaping (_ resumePosition: Double?, _ watchState: LeafItemUserData?) -> Void
    ) {
        resumeLookupTask?.cancel()
        resumeLookupTask = nil
        guard !startFromBeginning else {
            play(nil, cached)
            return
        }
        resumeLookupTask = Task {
            let state = await refreshedResumeState(contentId: id)
            guard !Task.isCancelled, isPageVisible else { return }
            resumeLookupTask = nil
            play(state.resumePosition(cached: cached), state.userData(cached: cached))
        }
    }

    private func refreshedResumeState(contentId id: String) async -> DetailResumeState {
        guard ConnectionMonitor.shared.isServerReachable else { return .unavailable }
        let libraryId = libraryId
        return await DetailResumeState.load {
            try await SiloAPI.shared.watchDetail(contentId: id, libraryId: libraryId).userData
        }
    }

    /// `detail`'s file in the edition picked for it: the selected episode's
    /// on a series page, else the movie's.
    private func effectiveVersion(for detail: ItemDetail, versionFileId: Int?) -> FileVersion? {
        DetailVersionSelection.displayVersion(
            versions: detail.versions ?? [],
            selectedFileId: versionFileId,
            lastFileId: detail.userData?.lastFileId,
            lastFileInProgress: detail.userData?.hasResumePoint ?? false,
            preferredQualityId: PlayerSettings.shared.connectionPreferredQuality,
            editionId: detail.contentId == nextUpPlaybackDetail?.contentId
                ? preferredNextUpEditionId
                : preferredEditionId,
            lastEditionKey: detail.userData?.lastEditionKey,
            variants: detail.playbackVariants
        )
    }

    private func effectiveVersion(for detail: ItemDetail?, versionFileId: Int?) -> FileVersion? {
        guard let detail else { return nil }
        return effectiveVersion(for: detail, versionFileId: versionFileId)
    }

    private func sanitizedAudioTrackIndex(
        for detail: ItemDetail,
        versionFileId: Int?,
        candidate: Int?
    ) -> Int? {
        guard let candidate else { return nil }
        guard let version = effectiveVersion(for: detail, versionFileId: versionFileId) else {
            return nil
        }
        let tracks = version.audioTracks ?? []
        return tracks.indices.contains(candidate) ? candidate : nil
    }

    private func sanitizedSubtitleTrackIndex(
        for detail: ItemDetail,
        versionFileId: Int?,
        candidate: Int?
    ) -> Int? {
        guard let candidate else { return nil }
        if candidate < 0 { return candidate }
        guard let version = effectiveVersion(for: detail, versionFileId: versionFileId) else {
            return nil
        }
        let available = version.subtitleTracks?.compactMap(\.selectionIndex) ?? []
        return available.contains(candidate) ? candidate : nil
    }

    private func sanitizedAudioTrackIndex(
        for detail: ItemDetail?,
        versionFileId: Int?,
        candidate: Int?
    ) -> Int? {
        guard let detail else { return nil }
        return sanitizedAudioTrackIndex(for: detail, versionFileId: versionFileId, candidate: candidate)
    }

    private func sanitizedSubtitleTrackIndex(
        for detail: ItemDetail?,
        versionFileId: Int?,
        candidate: Int?
    ) -> Int? {
        guard let detail else { return nil }
        return sanitizedSubtitleTrackIndex(for: detail, versionFileId: versionFileId, candidate: candidate)
    }

    // MARK: - Track-choice persistence
    //
    // Selector picks are remembered server-side (web-app parity):
    // episodes key by series id so one choice covers the series, movies
    // by their own content id. "Auto" (nil) clears the override so the
    // library/profile cascade applies again.

    /// Reflect a server-remembered subtitle override in the selector on
    /// entry. `preferredSubtitleTrackIndex` is per-visit state, so
    /// without this the selector always reopens on "Auto" even though
    /// the pick was persisted; audio doesn't need an equivalent because
    /// `resolvedAudioOrdinal` falls back to `effectiveAudioTrackIndex`.
    private func seedSubtitleOverrideIfNeeded() {
        if PlayerSettings.shared.subtitleMatchesSystemAppearance {
            if !viewModel.preferredSubtitleTrackWasManuallySelected {
                preferredSubtitleTrackIndex = nil
            }
            return
        }
        guard !viewModel.preferredSubtitleTrackWasManuallySelected,
              preferredSubtitleTrackIndex == nil,
              let detail = viewModel.detail else { return }
        preferredSubtitleTrackIndex = DetailPlaybackFormatting.launchPreferredSubtitleIndex(
            version: effectiveVersion(for: detail, versionFileId: preferredVersionFileId),
            signature: detail.effectiveSubtitleTrackSignature,
            mode: detail.effectiveSubtitleMode,
            showForced: detail.showsForcedSubtitles,
            usesDeviceSettings: PlayerSettings.shared.subtitleMatchesSystemAppearance
        )
    }

    private func prefKey(for detail: ItemDetail?) -> String? {
        TrackSelectionPersistence.prefKey(seriesId: detail?.seriesId, contentId: detail?.contentId)
    }

    private func persistAudioSelection(
        prefKey: String?,
        version: FileVersion?,
        requested: Int?,
        sanitized: Int?
    ) {
        guard let prefKey else { return }
        guard let requested else {
            TrackSelectionPersistence.clearAudio(prefKey: prefKey)
            return
        }
        guard requested == sanitized,
              let version,
              let request = TrackSelectionPersistence.audioRequest(version: version, ordinal: requested)
        else { return }
        TrackSelectionPersistence.saveAudio(prefKey: prefKey, request: request)
    }

    private func persistSubtitleSelection(
        prefKey: String?,
        version: FileVersion?,
        requested: Int?,
        sanitized: Int?
    ) {
        guard let prefKey else { return }
        guard let requested else {
            TrackSelectionPersistence.clearSubtitle(prefKey: prefKey)
            return
        }
        guard requested == sanitized, let version,
              let request = TrackSelectionPersistence.subtitleRequest(version: version, ffIndex: requested)
        else { return }
        TrackSelectionPersistence.saveSubtitle(prefKey: prefKey, request: request)
    }

    /// Whether the selected season is one the library has no files for.
    private var selectsUnavailableSeason: Bool {
        EpisodeGapRules.selectsUnavailableSeason(library: viewModel.seasons, selected: viewModel.selectedSeason)
    }

    /// Which episodes each loaded row folds in, anchor first.
    private var seriesEpisodeFoldKey: [[String]] {
        viewModel.seriesEpisodeWindow.episodes.map { row in
            [row.contentId] + (row.spannedEpisodes ?? []).map(\.contentId)
        }
    }

    /// A route to an episode a multi-episode video plays (E16 of E15–E16)
    /// lands on that video's card: the season list has none of its own.
    private func selectFoldedEpisodeAnchor() {
        let episodes = viewModel.seriesEpisodeWindow.episodes
        guard let id = activeSeriesEpisodeContentId,
              let anchor = episodes.row(for: id), anchor.contentId != id else { return }
        activeSeriesEpisodeContentId = anchor.contentId
        seriesEpisodeSelectionRequest &+= 1
    }

    private func seriesNextUpEpisode(for detail: ItemDetail) -> EpisodeListItem? {
        guard detail.type == "series" else { return nil }
        // A folded episode (E16 of E15–E16) resolves to its row before
        // `selectFoldedEpisodeAnchor` rewrites the active ID.
        if let activeSeriesEpisodeContentId,
           let active = viewModel.seriesEpisodeWindow.episodes.row(for: activeSeriesEpisodeContentId) {
            return active
        }
        return viewModel.episodes.preferredResumeEpisode()
    }

    private func seriesNextUpEpisodeContentId(for detail: ItemDetail) -> String? {
        seriesNextUpEpisode(for: detail)?.contentId
    }

    private func loadSeriesNextUpPlaybackDetail(for detail: ItemDetail) async {
        guard let nextUp = seriesNextUpEpisode(for: detail) else {
            nextUpPlaybackDetail = nil
            nextUpCatalogDetail = nil
            preferredNextUpFileId = nil
            preferredNextUpEditionId = nil
            preferredNextUpAudioTrackIndex = nil
            preferredNextUpSubtitleTrackIndex = nil
            viewModel.preferredNextUpSubtitleTrackWasManuallySelected = false
            didClearNextUpSubtitleOverride = false
            return
        }

        let cached: ItemDetail? = ResponseCache.shared.get(
            CacheKey.itemDetail(nextUp.contentId, libraryId: libraryId)
        )
        let usableCached = cached?.versions?.isEmpty == false ? cached : nil
        nextUpPlaybackDetail = usableCached
        nextUpCatalogDetail = nil
        preferredNextUpFileId = nil
        preferredNextUpEditionId = nil
        preferredNextUpAudioTrackIndex = nil
        preferredNextUpSubtitleTrackIndex = nil
        viewModel.preferredNextUpSubtitleTrackWasManuallySelected = false
        didClearNextUpSubtitleOverride = false
        if let usableCached {
            preferredNextUpSubtitleTrackIndex = DetailPlaybackFormatting.launchPreferredSubtitleIndex(
                version: effectiveVersion(for: usableCached, versionFileId: nil),
                signature: usableCached.effectiveSubtitleTrackSignature,
                mode: usableCached.effectiveSubtitleMode,
                showForced: usableCached.showsForcedSubtitles,
                usesDeviceSettings: PlayerSettings.shared.subtitleMatchesSystemAppearance
            )
        }
        let subtitlePickCountAtLoad = nextUpSubtitlePickCount

        do {
            // Paint the episode and any cached selectors immediately. Wait
            // only on uncached network work while focus sweeps through cards.
            if activeSeriesEpisodeContentId != nil {
                try await Task.sleep(for: .milliseconds(120))
            }
            // The watch request doesn't depend on the catalog item; run both at once.
            async let watchDetail = try? MetadataRequestPool.shared.watchDetail(
                contentId: nextUp.contentId,
                libraryId: libraryId
            )
            let item = try await MetadataRequestPool.shared.itemDetail(contentId: nextUp.contentId, libraryId: libraryId)
            guard !Task.isCancelled else { return }
            nextUpCatalogDetail = item
            let watch = await watchDetail
            let enriched = applyingPlaybackMetadata(watch, to: item, contentId: nextUp.contentId)
            guard !Task.isCancelled else { return }
            let resolved: ItemDetail?
            if let enriched, enriched.versions?.isEmpty == false {
                ResponseCache.shared.set(enriched, for: CacheKey.itemDetail(nextUp.contentId, libraryId: libraryId))
                resolved = enriched
            } else if let usableCached {
                resolved = usableCached
            } else {
                resolved = enriched
            }
            nextUpPlaybackDetail = resolved
            if let resolved {
                // Keep a Subtitles pick made while this ran when the page
                // still shows the file it was picked on and that file still
                // offers it. Otherwise re-derive the preference on the file
                // the page shows.
                let keepsPick = nextUpSubtitlePickCount != subtitlePickCountAtLoad
                    && DetailPlaybackFormatting.keepsManualSubtitlePick(
                        preferredNextUpSubtitleTrackIndex,
                        pickedFileId: nextUpSubtitlePickFileId,
                        reloadedFileId: effectiveVersion(for: resolved, versionFileId: preferredNextUpFileId)?.fileId
                    ) { index in
                        sanitizedSubtitleTrackIndex(
                            for: resolved,
                            versionFileId: preferredNextUpFileId,
                            candidate: index
                        ) != nil
                    }
                if !keepsPick {
                    viewModel.preferredNextUpSubtitleTrackWasManuallySelected = false
                    preferredNextUpSubtitleTrackIndex = DetailPlaybackFormatting.launchPreferredSubtitleIndex(
                        version: effectiveVersion(for: resolved, versionFileId: preferredNextUpFileId),
                        signature: resolved.effectiveSubtitleTrackSignature,
                        mode: resolved.effectiveSubtitleMode,
                        showForced: resolved.showsForcedSubtitles,
                        usesDeviceSettings: PlayerSettings.shared.subtitleMatchesSystemAppearance
                    )
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            if usableCached == nil {
                nextUpPlaybackDetail = nil
            }
        }

        // Neighbor playback data is speculative. Keep it out of the selected
        // episode's critical path so its detail and artwork get first use of
        // the network and decoder queues.
        do {
            try await Task.sleep(for: .milliseconds(1_200))
        } catch {
            return
        }
        await prefetchAdjacentEpisodePlayback(around: nextUp)
    }

    /// Warm the immediate neighbors without publishing either one. Moving
    /// laterally can then swap the selector and hero from ResponseCache while
    /// the fresh request silently validates the data.
    private func prefetchAdjacentEpisodePlayback(
        around episode: EpisodeListItem
    ) async {
        let episodes = viewModel.seriesEpisodeWindow.episodes
        guard let index = episodes.firstIndex(where: {
            $0.contentId == episode.contentId
        }) else { return }

        let neighborIndices = [index - 1, index + 1]
            .filter { episodes.indices.contains($0) }

        for neighborIndex in neighborIndices {
            guard !Task.isCancelled else { return }
            let neighbor = episodes[neighborIndex]
            let cached: ItemDetail? = ResponseCache.shared.get(
                CacheKey.itemDetail(neighbor.contentId, libraryId: libraryId)
            )
            if cached?.versions?.isEmpty == false { continue }

            guard let item = try? await MetadataRequestPool.shared.itemDetail(
                contentId: neighbor.contentId,
                libraryId: libraryId
            ), !Task.isCancelled else { continue }
            guard let enriched = await enrichPlaybackMetadata(
                for: item,
                contentId: neighbor.contentId
            ), enriched.versions?.isEmpty == false else { continue }
            guard !Task.isCancelled else { return }
            ResponseCache.shared.set(
                enriched,
                for: CacheKey.itemDetail(neighbor.contentId, libraryId: libraryId)
            )
        }
    }

    /// Load only the neighboring pages, walking through known empty seasons.
    /// Keep artwork warming to the cards beside each boundary, not every still
    /// in two potentially enormous seasons. The rail loads visible art lazily.
    private func prefetchAdjacentSeriesSeasons(for detail: ItemDetail) async {
        guard detail.type == "series", let selected = viewModel.selectedSeason?.seasonNumber else { return }
        // Another season's failure is not this rail's, library or fileless.
        carouselLoadFailed = false
        let order = SeriesEpisodeWindow.orderedSeasons(viewModel.seasons)
        guard let selectedIndex = order.firstIndex(where: { $0.seasonNumber == selected }) else { return }
        viewModel.episodesBySeason = SeriesEpisodeWindow.retainedPages(
            seasons: viewModel.seasons, selected: selected, pages: viewModel.episodesBySeason
        )
        async let previous: Void = prefetchSeriesSeasonNeighbor(
            direction: -1, order: order, selectedIndex: selectedIndex, detail: detail
        )
        async let next: Void = prefetchSeriesSeasonNeighbor(
            direction: 1, order: order, selectedIndex: selectedIndex, detail: detail
        )
        _ = await (previous, next)
    }

    private func prefetchSeriesSeasonNeighbor(
        direction: Int, order: [Season], selectedIndex: Int, detail: ItemDetail
    ) async {
        let selected = order[selectedIndex].seasonNumber
        var index = selectedIndex + direction
        // Short seasons need several pages before the rail has a full row.
        // Count cards, not rows: the rail drops repeated episode ids.
        var seen = Set((viewModel.episodesBySeason[selected] ?? []).map(\.contentId))
        var loadedCount = 0
        while order.indices.contains(index), loadedCount < SeriesEpisodeWindow.minimumEpisodesPerSide {
            guard !Task.isCancelled, viewModel.selectedSeason?.seasonNumber == selected else { return }
            let season = order[index]
            if let page = viewModel.episodesBySeason[season.seasonNumber] {
                loadedCount += page.filter { seen.insert($0.contentId).inserted }.count
                index += direction
                continue
            }
            let key = CacheKey.itemEpisodes(seriesId: detail.contentId, seasonNumber: season.seasonNumber, libraryId: libraryId)
            do {
                let response: EpisodesResponse
                if let cached: EpisodesResponse = ResponseCache.shared.get(key) {
                    response = cached
                } else if viewModel.episodePagesRevision != 0 {
                    // A watched change dropped these pages. A shared request
                    // sent before the write could still be in flight and would
                    // hand back the old state, so read the server directly.
                    response = try await SiloAPI.shared.episodes(
                        seriesId: detail.contentId, seasonNumber: season.seasonNumber,
                        libraryId: libraryId
                    )
                } else {
                    response = try await MetadataRequestPool.shared.episodes(
                        seriesId: detail.contentId, seasonNumber: season.seasonNumber,
                        libraryId: libraryId
                    )
                }
                guard !Task.isCancelled, viewModel.selectedSeason?.seasonNumber == selected,
                      viewModel.detail?.contentId == detail.contentId else { return }
                ResponseCache.shared.set(response, for: key)
                let sorted = response.episodes.sorted { $0.episodeNumber < $1.episodeNumber }
                // A foreground selection may already have published newer progress.
                if viewModel.episodesBySeason[season.seasonNumber] == nil {
                    viewModel.episodesBySeason[season.seasonNumber] = sorted
                }
                viewModel.episodesBySeason = SeriesEpisodeWindow.retainedPages(
                    seasons: viewModel.seasons, selected: selected, pages: viewModel.episodesBySeason
                )
                let edgeEpisodes = direction < 0 ? Array(sorted.suffix(3)) : Array(sorted.prefix(3))
                PosterImageCache.prefetchArtworkData(edgeEpisodes.compactMap {
                    $0.stillUrl.flatMap(URL.init(string:))
                })
                loadedCount += sorted.filter { seen.insert($0.contentId).inserted }.count
                index += direction
            } catch {
                guard !Task.isCancelled else { return }
                carouselLoadFailed = true
                break
            }
        }
    }

    private func enrichPlaybackMetadata(for item: ItemDetail, contentId: String) async -> ItemDetail? {
        guard item.type != "series" else { return item }
        let watchDetail = try? await MetadataRequestPool.shared.watchDetail(contentId: contentId, libraryId: libraryId)
        return applyingPlaybackMetadata(watchDetail, to: item, contentId: contentId)
    }

    /// The catalog item with the watch detail's playback fields; nil when the
    /// watch request failed. Series items need no playback fields.
    private func applyingPlaybackMetadata(
        _ watchDetail: WatchDetail?,
        to item: ItemDetail,
        contentId: String
    ) -> ItemDetail? {
        guard item.type != "series" else { return item }
        guard let watchDetail else { return nil }
        ResponseCache.shared.set(watchDetail, for: CacheKey.itemWatchDetail(contentId, libraryId: libraryId))
        return ItemDetail(
            contentId: item.contentId,
            type: item.type,
            status: item.status,
            title: item.title,
            sortTitle: item.sortTitle,
            originalTitle: item.originalTitle,
            originalLanguage: item.originalLanguage,
            showStatus: item.showStatus,
            year: item.year,
            overview: item.overview,
            tagline: item.tagline,
            runtime: item.runtime,
            contentRating: item.contentRating,
            advisoryAge: item.advisoryAge,
            advisorySource: item.advisorySource,
            genres: item.genres,
            ratingImdb: item.ratingImdb,
            ratingTmdb: item.ratingTmdb,
            ratingRtCritic: item.ratingRtCritic,
            ratingRtAudience: item.ratingRtAudience,
            ratings: item.ratings,
            imdbId: item.imdbId,
            tmdbId: item.tmdbId,
            tvdbId: item.tvdbId,
            cast: item.cast,
            crew: item.crew,
            studios: item.studios,
            networks: item.networks,
            countries: item.countries,
            releaseDate: item.releaseDate,
            firstAirDate: item.firstAirDate,
            lastAirDate: item.lastAirDate,
            posterIsEpisodeStill: item.posterIsEpisodeStill,
            backdropIsEpisodeStill: item.backdropIsEpisodeStill,
            posterUrl: item.posterUrl,
            posterThumbhash: item.posterThumbhash,
            backdropUrl: item.backdropUrl,
            backdropThumbhash: item.backdropThumbhash,
            logoUrl: item.logoUrl,
            seasonCount: item.seasonCount,
            seriesId: item.seriesId,
            seriesTitle: item.seriesTitle,
            seasonNumber: item.seasonNumber,
            episodeNumber: item.episodeNumber,
            episodeCount: item.episodeCount,
            airDate: item.airDate,
            episodeLabels: item.episodeLabels,
            isSpecials: item.isSpecials,
            userData: item.userData,
            versions: item.listedVersions(from: watchDetail.versions),
            playbackVariants: item.playbackVariants,
            subtitles: watchDetail.subtitles,
            intro: watchDetail.intro,
            credits: watchDetail.credits,
            effectiveSubtitleMode: watchDetail.effectiveSubtitleMode,
            effectiveShowForcedSubtitles: watchDetail.effectiveShowForcedSubtitles,
            effectiveSubtitleTrackSignature: watchDetail.effectiveSubtitleTrackSignature,
            overlaySummary: item.overlaySummary,
            audiobook: item.audiobook,
            pendingTranslationLanguage: item.pendingTranslationLanguage,
            // Catalog-only fields: the watch detail knows nothing about
            // them, so they must be carried across or the trailers rail
            // would disappear the moment enrichment succeeds.
            videos: item.videos,
            extras: item.extras,
            machineTranslatedFields: item.machineTranslatedFields,
            themes: item.themes
        )
    }
}

#endif
