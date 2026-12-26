import Foundation

@Observable
@MainActor
class ItemDetailViewModel {
    let libraryId: Int?

    init(
        libraryId: Int? = nil,
        descriptionTranslation: DescriptionTranslationCoordinator? = nil,
        seasonDescriptionTranslation: DescriptionTranslationCoordinator? = nil
    ) {
        self.libraryId = libraryId
        self.descriptionTranslation = descriptionTranslation ?? DescriptionTranslationCoordinator()
        self.seasonDescriptionTranslation = seasonDescriptionTranslation ?? DescriptionTranslationCoordinator()
    }

    var detail: ItemDetail? {
        didSet {
            let provisional = isAdoptingSeed && detail != nil
            if isDetailProvisional != provisional { isDetailProvisional = provisional }
            #if DEBUG
            guard let detail else { return }
            DetailLoadTrace.registerHeroArtwork(
                detail.backdropUrl.flatMap { $0.isEmpty ? nil : $0 } ?? detail.posterUrl,
                isProvisional: provisional
            )
            DetailLoadTrace.mark(.detailFirst)
            #endif
        }
    }
    /// True while `detail` is the seed built from the tapped card rather
    /// than a fetched detail. It has no files, watch state, cast or crew, so
    /// the page shows those parts in their loading form until any fetched
    /// detail replaces it, which clears this.
    private(set) var isDetailProvisional = false
    @ObservationIgnored private var isAdoptingSeed = false
    /// The artwork the card seed drew, kept after the fetched detail replaces
    /// the seed so the hero can show it until the detail's larger artwork
    /// has loaded. Nil when the page did not start from a seed.
    private(set) var seedArtwork: DetailSeedArtwork?
    var error: ErrorState?
    /// The movie's box set, drawn as a row after the extras. Nil while it
    /// loads, for a movie in no box set, and for anything but a movie.
    private(set) var boxSet: CatalogBoxSetDetail?
    @ObservationIgnored private var boxSetTask: Task<Void, Never>?
    /// The collections holding the movie or series, drawn as a row on its
    /// page. Nil while it loads, when the first read fails, on a server
    /// without the read, and for anything but a movie or series. A failed
    /// reread keeps the last answer.
    private(set) var itemCollections: CatalogItemCollections?
    @ObservationIgnored private var itemCollectionsTask: Task<Void, Never>?

    // Catalog metadata and the hierarchy finish independently. An empty array
    // is only an empty result after its request has succeeded.
    enum HierarchyLoadState { case idle, loading, loaded, failed }
    var seasonsLoadState: HierarchyLoadState = .idle {
        didSet {
            let failed = seasonsLoadState == .failed
            if seasonsLoadFailed != failed { seasonsLoadFailed = failed }
        }
    }
    /// `seasonsLoadState == .failed`, stored apart so a page reading only
    /// whether it failed is not redrawn by a silent refresh moving the state
    /// from loaded to loading and back.
    private(set) var seasonsLoadFailed = false
    var episodesLoadFailed = false
    private var failedEpisodeSeasonNumber: Int?
    private var seasonsLoadGeneration = 0
    private var detailLoadGeneration = 0

    /// Also invalidates unstructured retry tasks when the route disappears.
    func cancelDetailLoading() {
        detailLoadGeneration += 1
        _ = beginDetailWrite()
        boxSetTask?.cancel()
        itemCollectionsTask?.cancel()
        seasonsLoadGeneration += 1
        episodeLoadGeneration += 1
        episodePersonalListRefreshGeneration += 1
        if seasonsLoadState == .loading { seasonsLoadState = .idle }
        isLoadingEpisodes = false
    }

    var isLoadingSeriesHierarchy: Bool {
        if seasons.isEmpty {
            return seasonsLoadState == .idle || seasonsLoadState == .loading
        }
        if isLoadingEpisodes { return true }
        // With a season selected the load state can't change the answer.
        // Not reading it keeps the page from redrawing while seasons it
        // already shows refresh.
        guard selectedSeason == nil else { return false }
        return seasonsLoadState == .loading
    }

    var seriesLoadErrorMessage: String? {
        if seasonsLoadFailed { return AppLanguage.string(.detailErrorLoadSeasons) }
        if episodesLoadFailed { return AppLanguage.string(.detailErrorLoadEpisodes) }
        return nil
    }

    func retrySeriesHierarchy(
        fetchSeasons: (@Sendable (String) async throws -> SeasonsResponse)? = nil,
        fetchEpisodes: (@Sendable (String, Int) async throws -> EpisodesResponse)? = nil
    ) async {
        guard let seriesId = seriesContentId else { return }
        if seasonsLoadState == .failed || selectedSeason == nil {
            let hadSelection = selectedSeason != nil
            let selectionGeneration = episodeLoadGeneration
            await loadSeasons(
                seriesId: seriesId,
                autoSelectInitial: !hadSelection,
                fetchSeasons: fetchSeasons,
                fetchEpisodes: fetchEpisodes
            )
            // A cold retry already loads its episode page. A warm retry may
            // need to recover both failures, unless the user selected elsewhere.
            guard hadSelection, !Task.isCancelled, seasonsLoadState == .loaded,
                  selectionGeneration == episodeLoadGeneration else { return }
        }
        // The seasons can also have failed before the selected page was read.
        let lacksPage = selectedSeason.map { currentEpisodePage($0.seasonNumber) == nil } ?? false
        // An earlier failure's number outlives its flag.
        let failedSeason = episodesLoadFailed
            ? seasons.first { $0.seasonNumber == failedEpisodeSeasonNumber } : nil
        if episodesLoadFailed || lacksPage, let target = failedSeason ?? selectedSeason {
            await selectSeason(target, forceRefresh: true, fetchEpisodes: fetchEpisodes)
        }
    }

    // Series-specific state
    var seasons: [Season] = [] {
        didSet {
            #if DEBUG
            if !seasons.isEmpty { DetailLoadTrace.mark(.seasons) }
            #endif
            #if os(tvOS)
            updateSeriesEpisodeWindow()
            #endif
        }
    }
    var selectedSeason: Season? {
        didSet {
            #if os(tvOS)
            updateSeriesEpisodeWindow()
            #endif
        }
    }
    /// Season to open on (from an episode/season link or Continue Watching)
    /// instead of the default pick. Cleared once that season's page loads or
    /// the user picks another.
    @ObservationIgnored var initialResumeSeasonNumber: Int?
    /// The season the series page opened on: the one it selected by itself
    /// once the seasons loaded. A selection stranded outside every list
    /// returns to it.
    private(set) var openingSeasonNumber: Int?
    /// The season a reload of the page (back from a trailer, an extra or
    /// the player) opens on: the selected one when the library has it. A
    /// missing or upcoming season has no episodes to read.
    var reloadSeasonNumber: Int? {
        EpisodeGapRules.selectsUnavailableSeason(library: seasons, selected: selectedSeason)
            ? nil : selectedSeason?.seasonNumber
    }
    /// The season whose own theme the page looks up: none for a missing or
    /// upcoming season, which has no files to own one, so the series' plays.
    var themeSeasonContentId: String? {
        EpisodeGapRules.selectsUnavailableSeason(library: seasons, selected: selectedSeason)
            ? nil : selectedSeason?.contentId
    }
    var episodes: [EpisodeListItem] = [] {
        didSet {
            #if DEBUG
            if !episodes.isEmpty { DetailLoadTrace.mark(.episodes) }
            #endif
        }
    }
    /// Route-scoped pages already loaded while browsing seasons. This keeps
    /// chip taps and iPad page swipes instant when the user comes back to a
    /// season, while `ResponseCache` remains the longer-lived cold-start tier.
    var episodesBySeason: [Int: [EpisodeListItem]] = [:] {
        didSet {
            #if os(tvOS)
            updateSeriesEpisodeWindow()
            #endif
        }
    }
    /// Counts the watched changes that outdated season pages, so the Apple TV
    /// rail reloads its neighbours and a read can tell which it came after.
    private(set) var episodePagesRevision = 0
    /// Apple TV seasons whose page a watched change outdated, with that
    /// change's revision. The rail shows several pages side by side, so each
    /// stays until its new one arrives; whatever loads it next reads it again.
    @ObservationIgnored private var outdatedEpisodePages: [Int: Int] = [:]

    /// The season's page in memory, unless it needs another read.
    func currentEpisodePage(_ seasonNumber: Int) -> [EpisodeListItem]? {
        outdatedEpisodePages[seasonNumber] == nil ? episodesBySeason[seasonNumber] : nil
    }

    /// Keeps the answer to a read that began at `revision`. One from before
    /// the season's watched change can only fill an empty row until it is
    /// read again.
    func storeEpisodePage(_ response: EpisodesResponse, seriesId: String, seasonNumber: Int, readAt revision: Int) {
        let page = response.sortedEpisodes
        if let change = outdatedEpisodePages[seasonNumber], revision < change {
            if episodesBySeason[seasonNumber] == nil { episodesBySeason[seasonNumber] = page }
            return
        }
        outdatedEpisodePages[seasonNumber] = nil
        if episodesBySeason[seasonNumber] != page { episodesBySeason[seasonNumber] = page }
        ResponseCache.shared.set(
            response,
            for: CacheKey.itemEpisodes(seriesId: seriesId, seasonNumber: seasonNumber, libraryId: libraryId)
        )
    }

    /// Reads the season just selected again when its page is outdated. The
    /// read runs on its own: focusing a card cancels the chip tap that
    /// selected the season. Any newer selection or load takes its place.
    private func refreshOutdatedPage(
        seasonNumber: Int,
        fetchEpisodes: (@Sendable (String, Int) async throws -> EpisodesResponse)? = nil
    ) {
        guard outdatedEpisodePages[seasonNumber] != nil, let seriesId = seriesContentId else { return }
        let generation = episodeLoadGeneration
        Task {
            guard generation == episodeLoadGeneration else { return }
            await loadEpisodes(seriesId: seriesId, seasonNumber: seasonNumber, fetchEpisodes: fetchEpisodes)
        }
    }

    var episodeFavoriteStates: [String: Bool] = [:]
    var episodeWatchlistStates: [String: Bool] = [:]
    var isLoadingEpisodes = false
    private var isUpdatingEpisodeWatched = false

    /// Protects local context-menu updates from older favorite lookups that
    /// finish after the user has already changed an episode's state.
    private var episodePersonalListMutationVersions: [String: Int] = [:]
    private var episodePersonalListRefreshGeneration = 0
    #if os(tvOS)
    /// Favorite lookups are below-fold decoration. Keep their bounded fanout
    /// out of the detail screen's initial metadata wave and cancel stale work
    /// when the user moves to another season.
    @ObservationIgnored
    private var episodePersonalListRefreshTask: Task<Void, Never>?
    #endif
    /// Cancels publication from an older season request after the user has
    /// already moved to another page.
    private var episodeLoadGeneration = 0
    /// Per season, how many description-translator reads have been
    /// published. Such a read always began after every load still in flight
    /// (otherwise its generation check fails), so a load that sees this move
    /// carries the older page and leaves the published one alone.
    private var translatedEpisodePublications: [Int: Int] = [:]
    #if !os(tvOS)
    /// Warms the other seasons' pages, nearest first, once the selected
    /// season is known, so a later chip tap is served from memory without
    /// slowing first paint.
    @ObservationIgnored
    private var seasonEpisodePrefetchTask: Task<Void, Never>?
    #endif
    /// Season whose episodes are actually painted. Used to roll back an
    /// optimistic chip/page selection if its request fails.
    private var loadedSeasonNumber: Int?
    /// Bumped by explicit season choices, not by automatic refreshes. A
    /// playback return that finishes loading after one leaves it alone.
    @ObservationIgnored private var seasonChoiceGeneration = 0

    /// Bumped by every writer of `detail` + `CacheKey.itemDetail`, so a load
    /// that started earlier but finishes later cannot publish over a newer
    /// payload.
    ///
    /// The race this closes: an entry `loadDetail` on a cache hit fetches the
    /// pre-refresh catalog payload and then suspends inside
    /// ``enrichPlaybackMetadata(for:contentId:)`` (a whole `/watch` round
    /// trip); the trailer poll publishes its newer, trailers-bearing payload
    /// meanwhile; the older load resumes and overwrites `detail` and the
    /// cache with the trailer-less item — the run reports `.found` and no
    /// rail appears.
    private var detailGeneration = 0
    /// Playback metadata is useful for the selectors, but it must never hold
    /// the whole first render behind a second network round-trip. The catalog
    /// payload paints immediately; this task upgrades it in place afterward.
    @ObservationIgnored
    private var playbackEnrichmentTask: Task<Void, Never>?

    // User actions
    var isFavorite = false
    var inWatchlist = false
    var isWatched = false
    /// Nil when the page can't offer Not interested: anything but a movie or
    /// series, or a server that predates the mark.
    var isNotInterested: Bool?
    /// The viewer's own rating of this movie or series, 1 to 10 (stars times
    /// two), nil when unrated. Shows a change at once, before the server
    /// confirms it; a failed change puts back `confirmedUserRating`. On a
    /// series page it is the series' rating, never the episode's.
    private(set) var userRating: Int?
    /// The last rating the server reported or accepted for this page's item.
    @ObservationIgnored private var confirmedUserRating: Int?
    /// Items with a rating write in flight, each with the newest value chosen
    /// while it runs. One write per item at a time.
    @ObservationIgnored private var ratingWrites: [String: QueuedRating] = [:]
    /// Bumped by every rating change, so a detail load that began before it
    /// does not seed the older rating. Kept apart from
    /// `userStateMutationGeneration`: a favorite or watchlist tap during a
    /// load must not stop the fetched rating from being taken.
    @ObservationIgnored private var ratingMutationGeneration = 0
    /// The item whose rating changed on this page since a load last seeded
    /// it. Until then `userRating` is newer than any payload for that item,
    /// so details published or cached meanwhile carry it.
    @ObservationIgnored private var ratedContentId: String?
    /// Invalidates favorite/watchlist lookups that began before a local
    /// mutation. Without this, a slow entry load can overwrite an optimistic
    /// button tap and put the stale pair back into `ResponseCache`.
    private var userStateMutationGeneration = 0
    /// Bumped by every watched change to this page's item, so an older
    /// toggle's response cannot reassert or roll back over a newer one.
    private var watchedToggleGeneration = 0
    private var watchedToggleInFlight: String?
    /// Owner captured when the detail load began. Membership reads and
    /// favorite/watchlist/watched writes from this page run under it, so a
    /// tap after a profile or server switch is refused instead of landing on
    /// the replacement owner.
    @ObservationIgnored
    private var personalStateOwner: CapturedOrdinaryRequestAuth?
    /// A failed or unconfirmed favorite/watchlist/watched change on this page.
    var personalStateNotice: PersonalStateNotice?

    #if os(tvOS)
    // tvOS pre-play selector state. ItemDetailCache retains this view model
    // while the user enters playback or navigates to another item, so manual
    // Version / Audio / Subtitle picks survive those round trips instead of
    // being reset every time the detail task restarts. The phone page keeps
    // its own per-visit copies in ItemDetailPhoneContent.
    var selection = DetailPlaybackSelection()
    /// As `selection`, for the selected episode.
    var nextUpSelection = DetailPlaybackSelection()
    #endif

    // Track the series contentId for season/episode loading
    private var seriesContentId: String?

    // MARK: Description translation

    /// On-view translation of the page's own description (movie, series,
    /// audiobook). See `ItemDetailViewModel+DescriptionTranslation`.
    let descriptionTranslation: DescriptionTranslationCoordinator
    /// On-view translation of the selected season's episode descriptions on
    /// a series page: the season's job covers its episodes.
    let seasonDescriptionTranslation: DescriptionTranslationCoordinator

    /// - Parameter preserveSeasonSelection: keep the season the user is
    ///   currently browsing instead of re-running the auto-select. Set by
    ///   background reloads that happen *while* the page is on screen (the
    ///   trailer fetch's found-path), where snapping the episode rail back to
    ///   the preferred initial season would yank the ground out from under
    ///   the user — under focus, on tvOS. Entry loads and the player-dismiss
    ///   reload leave it false: there, re-picking the season is the point.
    func loadDetail(
        contentId: String,
        preserveSeasonSelection: Bool = false,
        coalescesMetadataRequests: Bool = true,
        fetchDetail: (@Sendable (String) async throws -> ItemDetail)? = nil,
        fetchSeasons: (@Sendable (String) async throws -> SeasonsResponse)? = nil,
        fetchEpisodes: (@Sendable (String, Int) async throws -> EpisodesResponse)? = nil
    ) async {
        guard !Task.isCancelled else { return }
        #if DEBUG
        defer { DetailLoadTrace.mark(.loadDone) }
        #endif
        detailLoadGeneration += 1
        let loadGeneration = detailLoadGeneration
        if let detail, detail.contentId != contentId {
            boxSetTask?.cancel()
            boxSet = nil
            itemCollectionsTask?.cancel()
            itemCollections = nil
            self.detail = nil
            seedArtwork = nil
            userRating = nil
            confirmedUserRating = nil
            ratedContentId = nil
            resetSeriesState()
        }
        if detail?.contentId != contentId {
            #if !os(tvOS)
            seasonEpisodePrefetchTask?.cancel()
            seasonEpisodePrefetchTask = nil
            #endif
        }

        // Stage 1 — hydrate from cache synchronously so the view paints
        // the last-known detail immediately. Anything missing (e.g.
        // first-ever visit) leaves the corresponding fields nil and the
        // view falls back to its skeleton.
        hydrateFromCache(contentId: contentId)

        // Claimed before the fetch, so "newer" means "started later" — a
        // trailer-found adopt that begins while this request is in flight
        // supersedes it even though it publishes first.
        let generation = beginDetailWrite()

        // Continue Watching identifies the series and season. Start the
        // catalog, seasons and requested episode page together.
        #if os(tvOS)
        // Only a cold episode route needs this shortcut. A page already
        // on screen can be returning from playback or refreshing a mutation.
        let resumeSeason = detail == nil && seriesContentId == contentId
            && coalescesMetadataRequests && !preserveSeasonSelection ? initialResumeSeasonNumber : nil
        #else
        let resumeSeason = preserveSeasonSelection ? nil : initialResumeSeasonNumber
        #endif
        async let resumeStructure = loadContinueWatchingStructure(
            contentId: contentId,
            seasonNumber: resumeSeason,
            detailGeneration: generation,
            fetchSeasons: fetchSeasons,
            fetchEpisodes: fetchEpisodes
        )
        // A page already known to be a series, from the card seed or a
        // cached detail, starts its seasons alongside the catalog too. The
        // resume path above covers its own series.
        let earlySeriesDetail = resumeSeason == nil && detail?.contentId == contentId
            && detail?.type == "series" ? detail : nil
        let seededAsSeries = isDetailProvisional && detail?.type == "series"
        async let earlySeriesStructure: Void = loadRelatedStructureIfKnown(
            earlySeriesDetail,
            contentId: contentId,
            preserveSeasonSelection: preserveSeasonSelection,
            coalescesMetadataRequests: coalescesMetadataRequests,
            fetchSeasons: fetchSeasons,
            fetchEpisodes: fetchEpisodes
        )

        error = nil

        do {
            let userStateGeneration = userStateMutationGeneration
            let ratingGeneration = ratingMutationGeneration
            personalStateOwner = await TokenStore.shared.captureOrdinaryRequestAuth()

            let item: ItemDetail
            if let fetchDetail {
                item = try await fetchDetail(contentId)
            } else if coalescesMetadataRequests {
                item = try await MetadataRequestPool.shared.itemDetail(contentId: contentId, libraryId: libraryId)
            } else {
                item = try await SiloAPI.shared.itemDetail(contentId: contentId, libraryId: libraryId)
            }
            // The v2 detail carries the viewer's flags, so favorite and
            // watchlist need no extra round trips. Independent of the detail
            // payload, so it still applies to a superseded load; an absent
            // `user_state` keeps whatever was hydrated from cache.
            if let userState = item.userState,
               !Task.isCancelled, loadGeneration == detailLoadGeneration {
                if userStateMutationGeneration == userStateGeneration {
                    isFavorite = userState.isFavorite
                    inWatchlist = userState.inWatchlist
                    isNotInterested = NotInterestedSync.canMark(item.type) ? userState.notInterested : nil
                    ResponseCache.shared.set(
                        UserItemState(isFavorite: userState.isFavorite, inWatchlist: userState.inWatchlist),
                        for: CacheKey.itemUserState(contentId)
                    )
                } else if isNotInterested == nil {
                    // A favorite or watchlist change raced this load. Not
                    // interested can't have changed, since the page couldn't
                    // offer it yet, so take the server's value.
                    isNotInterested = NotInterestedSync.canMark(item.type) ? userState.notInterested : nil
                }
            }
            let enriched = await adoptDetail(
                item,
                contentId: contentId,
                generation: generation,
                coalescesMetadataRequest: coalescesMetadataRequests
            )

            // Superseded: a newer payload is already on screen. Deriving
            // watched state or the season/episode structure from this older
            // copy would undo parts of it (and re-run the season auto-select
            // under the user).
            guard let enriched else {
                // Its seasons are still wanted when a translated description,
                // rather than a newer load, took its place. Returning would
                // cancel them.
                if earlySeriesDetail != nil, loadGeneration == detailLoadGeneration {
                    await earlySeriesStructure
                }
                return
            }

            // A Watched tap or rating change made while this request was in
            // flight wins.
            if userStateMutationGeneration == userStateGeneration {
                isWatched = enriched.userData?.played ?? false
            }
            if ratingMutationGeneration == ratingGeneration {
                seedUserRating(from: enriched)
            }

            refreshBoxSet(for: enriched)
            refreshItemCollections(for: enriched)

            if seededAsSeries || resumeSeason != nil, enriched.type != "series" {
                // The card said series and the server says otherwise. Drop
                // what the seed started; the structure loads left unawaited
                // here are cancelled when this scope ends.
                resetSeriesState()
            } else if earlySeriesDetail != nil {
                await earlySeriesStructure
            } else if resumeSeason != nil {
                let didLoadResumeStructure = await resumeStructure
                // The catalog and hierarchy must both succeed before consuming
                // the entry intent. A catalog error retries loadDetail directly.
                if didLoadResumeStructure, !Task.isCancelled,
                   generation == detailGeneration,
                   initialResumeSeasonNumber == resumeSeason {
                    initialResumeSeasonNumber = nil
                }
                #if !os(tvOS)
                if !Task.isCancelled, generation == detailGeneration,
                   let selectedSeason {
                    // Secondary seasons/favorites stay outside the resume
                    // page's initial metadata wave.
                    startEpisodePagePrefetch(
                        seriesId: contentId, seasons: seasons, selectedSeason: selectedSeason
                    )
                    await refreshEpisodePersonalListStates(for: episodes)
                }
                #endif
            } else {
                await loadRelatedStructure(
                    for: enriched,
                    contentId: contentId,
                    preserveSeasonSelection: preserveSeasonSelection,
                    coalescesMetadataRequests: coalescesMetadataRequests,
                    fetchSeasons: fetchSeasons,
                    fetchEpisodes: fetchEpisodes
                )
            }
        } catch let err {
            guard !Task.isCancelled, loadGeneration == detailLoadGeneration else { return }
            // A card seed is not a loaded page: without the fetched detail
            // nothing on it can play, so the error and its Retry replace it.
            if detail == nil || isDetailProvisional {
                self.error = ErrorState(err)
            }
        }
    }

    /// Forget the season and episode structure, invalidating loads in flight.
    private func resetSeriesState() {
        seasonsLoadGeneration += 1
        episodeLoadGeneration += 1
        seriesContentId = nil
        seasons = []
        selectedSeason = nil
        openingSeasonNumber = nil
        episodes = []
        episodesBySeason = [:]
        outdatedEpisodePages = [:]
        loadedSeasonNumber = nil
        seasonsLoadState = .idle
        episodesLoadFailed = false
        isLoadingEpisodes = false
        #if !os(tvOS)
        seasonEpisodePrefetchTask?.cancel()
        seasonEpisodePrefetchTask = nil
        #endif
    }

    /// Reads the movie's box set beside the page's own refresh, so watched
    /// badges follow the player and Mark as Watched. A failed reread keeps
    /// the row on screen; the server answering "no box set" removes it.
    private func refreshBoxSet(for item: ItemDetail) {
        guard item.type == "movie" else {
            boxSetTask?.cancel()
            boxSet = nil
            return
        }
        let contentId = item.contentId
        boxSetTask?.cancel()
        boxSetTask = Task { [weak self, libraryId] in
            let fresh: CatalogBoxSetDetail?
            do {
                fresh = try await SiloAPI.shared.itemBoxSet(contentId: contentId, libraryId: libraryId)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.detail?.contentId == contentId else { return }
            self.boxSet = fresh
        }
    }

    /// Rereads the collections row after a collection's titles change, for
    /// example when this title is added to one from its own page.
    func reloadItemCollections() {
        guard let detail else { return }
        refreshItemCollections(for: detail)
    }

    /// Reads the collections holding the movie or series beside the page's
    /// own refresh. As with the box set and on web, a failed reread keeps
    /// the row on screen; the server answering "none" removes it.
    private func refreshItemCollections(for item: ItemDetail) {
        itemCollectionsTask?.cancel()
        guard SiloMediaType.isMovieLibrary(item.type) || SiloMediaType.isSeries(item.type) else {
            itemCollections = nil
            return
        }
        let contentId = item.contentId
        itemCollectionsTask = Task { [weak self, libraryId] in
            let fresh: CatalogItemCollections?
            do {
                fresh = try await SiloAPI.shared.itemCollections(contentId: contentId, libraryId: libraryId)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.detail?.contentId == contentId else { return }
            if self.itemCollections != fresh { self.itemCollections = fresh }
        }
    }

    /// Claim the right to publish into `detail`, invalidating any write that
    /// claimed earlier and hasn't landed yet.
    private func beginDetailWrite() -> Int {
        playbackEnrichmentTask?.cancel()
        playbackEnrichmentTask = nil
        detailGeneration += 1
        return detailGeneration
    }

    /// Publish a payload the caller re-fetched itself, taking the generation
    /// with it so an in-flight load can't land its older copy afterwards.
    /// Used by the description translator, which polls the catalog directly
    /// and (deliberately) skips playback enrichment. The page keeps its
    /// subtitle preview, and a `/watch` read already under way goes on to
    /// deliver a missing one.
    func publishRefetchedDetail(_ item: ItemDetail, contentId: String) {
        detailGeneration += 1
        let published = item.keepingSubtitlePreview(of: detail)
        detail = published
        ResponseCache.shared.set(published, for: CacheKey.itemDetail(contentId, libraryId: libraryId))
    }

    /// Publish and cache the catalog payload immediately, then fill in
    /// playback-only fields from `/watch/{id}` in the background so a cold
    /// visit paints after one request.
    ///
    /// Returns `nil` — publishing nothing — when a newer write claimed the
    /// slot before this catalog payload arrived.
    private func adoptDetail(
        _ item: ItemDetail,
        contentId: String,
        generation: Int,
        coalescesMetadataRequest: Bool = true
    ) async -> ItemDetail? {
        guard !Task.isCancelled, generation == detailGeneration else { return nil }

        #if os(tvOS)
        // Non-blocking: the movie cast portraits join the already-installed
        // shared image pipeline as soon as the existing catalog payload lands.
        // No metadata request or navigation gate is added here.
        PosterImageCache.prefetchVisibleMovieCast(for: item)
        #endif

        let item = carryingPageRating(item)
        let initial: ItemDetail
        if item.supportsPlaybackMetadata,
           let cachedWatchDetail: WatchDetail = ResponseCache.shared.get(
               CacheKey.itemWatchDetail(contentId, libraryId: libraryId)
           ), cachedWatchDetail.knowsTracks(of: item) {
            initial = item.applyingPlaybackMetadata(cachedWatchDetail)
        } else {
            initial = item
        }

        detail = initial
        #if DEBUG
        DetailLoadTrace.mark(.detailNetwork)
        #endif
        ResponseCache.shared.set(initial, for: CacheKey.itemDetail(contentId, libraryId: libraryId))
        // The fetched detail supersedes the card's, which may be older.
        DetailSeedStore.discard(contentId: contentId)

        guard item.supportsPlaybackMetadata else { return initial }

        // A newer load cancels this; see `beginDetailWrite`.
        playbackEnrichmentTask = Task { [weak self] in
            guard let self,
                  let fetched = await self.enrichPlaybackMetadata(
                      for: item,
                      contentId: contentId,
                      generation: generation,
                      coalescesMetadataRequest: coalescesMetadataRequest
                  ),
                  !Task.isCancelled else { return }
            guard generation == self.detailGeneration else {
                // A translated description replaced the payload this answer
                // belongs to. It only settles the subtitle preview, also of
                // the cached detail if no change dropped that.
                let shown = self.detail?.keepingSubtitlePreview(of: fetched)
                self.detail = shown
                ResponseCache.shared.update(
                    CacheKey.itemDetail(contentId, libraryId: self.libraryId), as: ItemDetail.self
                ) { $0.hasWatchDetailSubtitlePolicy = shown?.hasWatchDetailSubtitlePolicy }
                return
            }
            // The rating may have changed while `/watch` was in flight.
            let enriched = self.carryingPageRating(fetched)

            self.detail = enriched
            #if DEBUG
            DetailLoadTrace.mark(.playbackMetadata)
            #endif
            ResponseCache.shared.set(enriched, for: CacheKey.itemDetail(contentId, libraryId: libraryId))
            self.playbackEnrichmentTask = nil
        }

        return initial
    }

    /// Load the season / episode structure a detail payload implies.
    ///
    /// Only Series owns the season list and episode browser.
    private func loadRelatedStructure(
        for enriched: ItemDetail,
        contentId: String,
        preserveSeasonSelection: Bool,
        coalescesMetadataRequests: Bool = true,
        fetchSeasons: (@Sendable (String) async throws -> SeasonsResponse)? = nil,
        fetchEpisodes: (@Sendable (String, Int) async throws -> EpisodesResponse)? = nil
    ) async {
        if enriched.type == "series" {
            seriesContentId = contentId
            let keepSeason = preserveSeasonSelection ? selectedSeason?.seasonNumber : nil
            let selectionGeneration = episodeLoadGeneration
            await loadSeasons(
                seriesId: contentId,
                autoSelectInitial: keepSeason == nil,
                coalescesMetadataRequest: coalescesMetadataRequests,
                fetchSeasons: fetchSeasons,
                fetchEpisodes: fetchEpisodes
            )
            if let keepSeason, selectionGeneration == episodeLoadGeneration, !Task.isCancelled {
                // Re-point at the freshly-loaded instance of the same
                // season so its progress counters are current, without
                // re-fetching the episode rail the user is looking at.
                if let retained = seasons.first(where: { $0.seasonNumber == keepSeason }) {
                    selectedSeason = retained
                } else if seasonsLoadState == .loaded,
                          // A missing or upcoming season picked in the season
                          // picker stays; the picker moves a stranded one.
                          !EpisodeGapRules.selectsUnavailableSeason(library: seasons, selected: selectedSeason),
                          let fallback = preferredInitialSeason(seasons: seasons) {
                    await selectSeason(fallback, forceRefresh: true, coalescesMetadataRequest: coalescesMetadataRequests,
                                       fetchEpisodes: fetchEpisodes)
                }
            }
        }
    }

    /// Start the structure a detail already in hand implies, before the
    /// catalog refresh answers. Nil does nothing.
    private func loadRelatedStructureIfKnown(
        _ knownDetail: ItemDetail?,
        contentId: String,
        preserveSeasonSelection: Bool,
        coalescesMetadataRequests: Bool,
        fetchSeasons: (@Sendable (String) async throws -> SeasonsResponse)?,
        fetchEpisodes: (@Sendable (String, Int) async throws -> EpisodesResponse)?
    ) async {
        guard let knownDetail else { return }
        await loadRelatedStructure(
            for: knownDetail,
            contentId: contentId,
            preserveSeasonSelection: preserveSeasonSelection,
            coalescesMetadataRequests: coalescesMetadataRequests,
            fetchSeasons: fetchSeasons,
            fetchEpisodes: fetchEpisodes
        )
    }

    /// Adopt a detail payload the caller already has in hand, taking the
    /// same path a `loadDetail` response would — enrichment, cache write,
    /// watched flag, season/episode structure — minus the catalog fetch that
    /// produced it and the favorite/watchlist round trips, which nothing
    /// about a background refresh invalidates. The watched flag is skipped
    /// when this page changed it after `watchedGeneration` was captured: the
    /// payload may predate that change.
    ///
    /// Enrichment failing is not fatal here: it returns the payload
    /// untouched, so the new trailers still render.
    ///
    /// Claiming a generation is what stops an entry `loadDetail` that is
    /// still suspended in enrichment from landing its older, trailer-less
    /// payload on top of this one afterwards.
    private func apply(
        item: ItemDetail,
        contentId: String,
        preserveSeasonSelection: Bool,
        watchedGeneration: Int
    ) async {
        let generation = beginDetailWrite()
        guard let enriched = await adoptDetail(
            item,
            contentId: contentId,
            generation: generation
        ) else { return }
        if userStateMutationGeneration == watchedGeneration {
            isWatched = enriched.userData?.played ?? false
        }
        await loadRelatedStructure(
            for: enriched,
            contentId: contentId,
            preserveSeasonSelection: preserveSeasonSelection
        )
    }

    /// Paint every cached fragment the screen knows how to render so a
    /// returning visit never starts from a blank state.
    func hydrateFromCache(contentId: String) {
        #if !os(tvOS)
        // The page owns this item's cache entries from here on.
        DetailPrewarmer.shared.noteOpened(contentId: contentId)
        #endif
        if detail == nil,
           let cached: ItemDetail = ResponseCache.shared.get(CacheKey.itemDetail(contentId, libraryId: libraryId)) {
            #if os(tvOS)
            // Start a disk/memory-cache promotion before the cached detail is
            // published into the first body evaluation.
            PosterImageCache.prefetchVisibleMovieCast(for: cached)
            #endif
            detail = cached
            #if DEBUG
            // A cached detail that already carries `/watch` (an earlier visit
            // or a prewarm) shows versions and tracks on its first frame.
            if cached.hasWatchDetailSubtitlePolicy == true { DetailLoadTrace.mark(.playbackMetadata) }
            #endif
            isWatched = cached.userData?.played ?? false
            seedUserRating(from: cached)

            if cached.type == "series" {
                seriesContentId = contentId
            }
        }
        #if !os(tvOS)
        // A first visit draws the card it was opened from until the catalog
        // answers. Never written to `CacheKey.itemDetail`: `adoptDetail` is
        // the only path that caches, and only fetched payloads reach it.
        #if DEBUG
        let seedsFromCard = !DetailLoadTrace.seedDisabled
        #else
        let seedsFromCard = true
        #endif
        if seedsFromCard, detail == nil, let seed = DetailSeedStore.seed(for: contentId) {
            isAdoptingSeed = true
            detail = seed
            isAdoptingSeed = false
            seedArtwork = DetailSeedArtwork(seed)
            if let userState = seed.userState {
                isFavorite = userState.isFavorite
                inWatchlist = userState.inWatchlist
                isWatched = userState.played
                isNotInterested = NotInterestedSync.canMark(seed.type) ? userState.notInterested : nil
            }
            if seed.type == "series" {
                seriesContentId = contentId
            }
        }
        #endif
        if let state: UserItemState = ResponseCache.shared.get(CacheKey.itemUserState(contentId)) {
            isFavorite = state.isFavorite
            inWatchlist = state.inWatchlist
        }
        if let seriesId = seriesContentId,
           seasons.isEmpty,
           let cached: SeasonsResponse = ResponseCache.shared.get(CacheKey.itemSeasons(seriesId, libraryId: libraryId)) {
            seasons = cached.seasons.sortedForDisplay()
            seasonsLoadState = .loaded
        }
        if let detail, let seriesId = seriesContentId, selectedSeason == nil {
            if detail.type == "series" {
                #if !os(tvOS)
                if let initialResumeSeasonNumber {
                    // A stale cache cannot decide that the requested season
                    // is missing. Wait for the authoritative hierarchy before
                    // offering playback from a fallback season.
                    selectedSeason = seasons.first { $0.seasonNumber == initialResumeSeasonNumber }
                    if selectedSeason == nil { isLoadingEpisodes = true }
                } else {
                    selectedSeason = preferredInitialSeason(seasons: seasons)
                }
                #else
                selectedSeason = preferredInitialSeason(seasons: seasons)
                #endif
            }
            // Both platforms can paint a warmed hierarchy on the first frame,
            // including a successful empty page. Refresh it silently afterward.
            if let seasonNumber = selectedSeason?.seasonNumber,
               episodes.isEmpty,
               let cached: EpisodesResponse = ResponseCache.shared.get(
                   CacheKey.itemEpisodes(seriesId: seriesId, seasonNumber: seasonNumber, libraryId: libraryId)
               ) {
                let sorted = cached.sortedEpisodes
                episodes = sorted
                episodesBySeason[seasonNumber] = sorted
                loadedSeasonNumber = seasonNumber
            }
        }
    }

    private func enrichPlaybackMetadata(
        for item: ItemDetail,
        contentId: String,
        generation: Int,
        coalescesMetadataRequest: Bool
    ) async -> ItemDetail? {
        do {
            let watchDetail: WatchDetail
            if coalescesMetadataRequest {
                watchDetail = try await MetadataRequestPool.shared.watchDetail(contentId: contentId, libraryId: libraryId)
            } else {
                watchDetail = try await SiloAPI.shared.watchDetail(contentId: contentId, libraryId: libraryId)
            }
            // Read before a translated description arrived, it may be out of
            // date by the next visit.
            if generation == detailGeneration {
                ResponseCache.shared.set(watchDetail, for: CacheKey.itemWatchDetail(contentId, libraryId: libraryId))
            }
            return item.applyingPlaybackMetadata(watchDetail)
        } catch {
            return nil
        }
    }

    // MARK: - Trailer fetch

    /// Manual "Find Trailers" driver, created on first use and wired to the
    /// live API plus this view model's own reload.
    ///
    /// `@ObservationIgnored` because the UI binds to the coordinator's own
    /// `@Observable` phase, not through this view model — and because the
    /// accessor below writes the slot on first read, which must not count as
    /// a state mutation during a view update.
    @ObservationIgnored
    private var trailerFetchStorage: TrailerFetchCoordinator?

    /// The item the in-flight run started on. Pins the whole run to one id:
    /// the closures below resolve `detail?.contentId` when they run, so
    /// without this a view model reused for another item mid-poll (tvOS
    /// keeps them cached) would poll the *new* item against the *old*
    /// item's baseline counts and could report a false "found".
    @ObservationIgnored
    private var trailerFetchContentId: String?

    var trailerFetch: TrailerFetchCoordinator {
        if let trailerFetchStorage { return trailerFetchStorage }
        // The closures resolve `contentId` when they run rather than
        // capturing it here, so a view model that gets reused for another
        // item can never address the old one — and the pin makes them fail
        // outright rather than quietly switch items mid-run.
        let coordinator = TrailerFetchCoordinator(
            request: { [weak self] in
                let contentId = try self?.pinnedTrailerFetchContentId()
                guard let contentId else { throw ItemDetailViewModelError.noItemLoaded }
                return try await SiloAPI.shared.requestTrailersRefresh(contentId: contentId)
            },
            fetchDetail: { [weak self, libraryId] in
                let contentId = try self?.pinnedTrailerFetchContentId()
                guard let contentId else { throw ItemDetailViewModelError.noItemLoaded }
                return try await SiloAPI.shared.itemDetail(contentId: contentId, libraryId: libraryId)
            }
        )
        trailerFetchStorage = coordinator
        return coordinator
    }

    /// The loaded item's id, but only while it is still the item the trailer
    /// run started on. Throws otherwise, which the coordinator treats as a
    /// transient failure (the poll keeps its baseline and settles out).
    private func pinnedTrailerFetchContentId() throws -> String {
        guard let contentId = detail?.contentId,
              contentId == trailerFetchContentId else {
            throw ItemDetailViewModelError.noItemLoaded
        }
        return contentId
    }

    /// Whether the "Find Trailers" action applies to what's on screen. The
    /// server only ever populates videos for movies and series.
    var supportsTrailerFetch: Bool {
        detail?.type == "movie" || detail?.type == "series"
    }

    /// - Parameter remoteVideosDisplayable: false when the caller's rail
    ///   cannot render remote (YouTube) cards — tvOS with no YouTube app
    ///   installed. iOS and macOS always can, so they leave it at true.
    func startTrailerFetch(remoteVideosDisplayable: Bool = true) {
        guard let contentId = detail?.contentId, supportsTrailerFetch else { return }
        trailerFetchContentId = contentId
        // Captured once per run: a resumed poll reuses this closure, and the
        // payload it finds may have been read before a later watched change.
        let watchedGeneration = userStateMutationGeneration
        trailerFetch.start(
            baseline: detail,
            remoteVideosDisplayable: remoteVideosDisplayable
        ) { [weak self] found in
            guard let self else { return }
            // Apply the payload the coordinator already observed the trailers
            // in, rather than fetching the same item a second time: a
            // transient failure there would leave the page on the old detail
            // even though the run has reported success. This lands while the
            // page is on screen, so the season the user is browsing must
            // survive it.
            guard found.contentId == contentId else {
                // Shouldn't happen (the run is pinned to one id), but a
                // mismatched payload must never be written under this id.
                await self.loadDetail(
                    contentId: contentId,
                    preserveSeasonSelection: true,
                    coalescesMetadataRequests: false
                )
                return
            }
            await self.apply(
                item: found,
                contentId: contentId,
                preserveSeasonSelection: true,
                watchedGeneration: watchedGeneration
            )
        }
    }

    /// Stop the poll when the page leaves the nav stack: the coordinator's
    /// task is not owned by SwiftUI's `.task` lifetime and would otherwise
    /// keep this view model alive and mutating.
    func stopTrailerFetch() {
        trailerFetchStorage?.stop()
    }

    /// Pick the poll back up when the page returns — e.g. the user played
    /// the movie mid-fetch, which cancelled it. No-op unless a poll was
    /// actually interrupted, and never re-POSTs (the slot is already spent).
    func resumeTrailerFetchIfNeeded() {
        trailerFetchStorage?.resumeIfInterrupted()
    }

    // MARK: - Seasons

    /// Resume-only entry: one request wave, with no alternate page or scroll
    /// implementation. Cached content stays painted during revalidation, and
    /// an intervening season tap wins over this initial selection.
    @discardableResult
    func loadContinueWatchingStructure(
        contentId: String,
        seasonNumber: Int?,
        detailGeneration expectedDetailGeneration: Int? = nil,
        fetchSeasons: (@Sendable (String) async throws -> SeasonsResponse)? = nil,
        fetchEpisodes: (@Sendable (String, Int) async throws -> EpisodesResponse)? = nil
    ) async -> Bool {
        guard let seasonNumber, !Task.isCancelled else { return false }
        let translationPublications = translatedEpisodePublications[seasonNumber, default: 0]
        let revision = episodePagesRevision
        seriesContentId = contentId
        seasonsLoadGeneration += 1
        let hierarchyGeneration = seasonsLoadGeneration
        episodeLoadGeneration += 1
        seasonsLoadState = .loading
        episodesLoadFailed = false
        let selectionGeneration = episodeLoadGeneration
        defer {
            if hierarchyGeneration == seasonsLoadGeneration, seasonsLoadState == .loading {
                seasonsLoadState = .idle
            }
            if hierarchyGeneration == seasonsLoadGeneration,
               selectionGeneration == episodeLoadGeneration, isLoadingEpisodes {
                isLoadingEpisodes = false
            }
        }
        if episodes.isEmpty, !isLoadingEpisodes { isLoadingEpisodes = true }
        let fetchSeasons = fetchSeasons ?? { [libraryId] in
            try await MetadataRequestPool.shared.seasons(seriesId: $0, libraryId: libraryId, posters: true)
        }
        let fetchEpisodes = fetchEpisodes ?? { [libraryId] in
            try await MetadataRequestPool.shared.episodes(seriesId: $0, seasonNumber: $1, libraryId: libraryId)
        }
        async let episodeResponse = try? fetchEpisodes(contentId, seasonNumber)
        let seasonResponse = try? await fetchSeasons(contentId)
        guard !Task.isCancelled,
              expectedDetailGeneration == nil || expectedDetailGeneration == detailGeneration,
              hierarchyGeneration == seasonsLoadGeneration,
              selectionGeneration == episodeLoadGeneration else { return false }

        seasonsLoadState = seasonResponse == nil ? .failed : .loaded
        if let seasonResponse {
            ResponseCache.shared.set(seasonResponse, for: CacheKey.itemSeasons(contentId, libraryId: libraryId))
            let sorted = seasonResponse.seasons.sortedForDisplay()
            if seasons != sorted { seasons = sorted }
        }
        let target = seasons.first { $0.seasonNumber == seasonNumber }
            ?? preferredInitialSeason(seasons: seasons)
        guard let target else {
            if seasonResponse != nil {
                selectedSeason = nil
                episodes = []
                episodesBySeason = [:]
                loadedSeasonNumber = nil
            }
            return false
        }
        if selectedSeason != target { selectedSeason = target }
        openingSeasonNumber = target.seasonNumber

        if target.seasonNumber != seasonNumber {
            // The requested season is missing; fall back to preferredInitialSeason.
            await selectSeason(target, forceRefresh: true, fetchEpisodes: fetchEpisodes)
            return seasonResponse != nil && !Task.isCancelled
                && (expectedDetailGeneration == nil || expectedDetailGeneration == detailGeneration)
                && selectedSeason?.seasonNumber == target.seasonNumber
                && loadedSeasonNumber == target.seasonNumber
        }

        if isLoadingEpisodes != episodes.isEmpty { isLoadingEpisodes = episodes.isEmpty }
        let response = await episodeResponse
        guard !Task.isCancelled,
              expectedDetailGeneration == nil || expectedDetailGeneration == detailGeneration,
              hierarchyGeneration == seasonsLoadGeneration,
              selectionGeneration == episodeLoadGeneration else { return false }
        if let response, translatedEpisodePublications[seasonNumber, default: 0] == translationPublications {
            storeEpisodePage(response, seriesId: contentId, seasonNumber: seasonNumber, readAt: revision)
            if let page = episodesBySeason[seasonNumber], episodes != page { episodes = page }
            loadedSeasonNumber = seasonNumber
        }
        episodesLoadFailed = response == nil
        failedEpisodeSeasonNumber = response == nil ? seasonNumber : nil
        if isLoadingEpisodes { isLoadingEpisodes = false }
        return seasonResponse != nil && response != nil
    }

    func loadSeasons(
        seriesId: String,
        autoSelectInitial: Bool = true,
        coalescesMetadataRequest: Bool = true,
        fetchSeasons: (@Sendable (String) async throws -> SeasonsResponse)? = nil,
        fetchEpisodes: (@Sendable (String, Int) async throws -> EpisodesResponse)? = nil
    ) async {
        guard !Task.isCancelled else { return }
        seriesContentId = seriesId
        seasonsLoadGeneration += 1
        let generation = seasonsLoadGeneration
        let previousLoadState = seasonsLoadState
        seasonsLoadState = .loading
        if autoSelectInitial { episodesLoadFailed = false }
        let selectionGeneration = episodeLoadGeneration
        defer {
            if generation == seasonsLoadGeneration, seasonsLoadState == .loading {
                seasonsLoadState = previousLoadState == .loading ? .idle : previousLoadState
            }
            // Cold episode routes start loading before hierarchy resolution.
            // Failure or an empty hierarchy must end that initial wait, but
            // must not clear a newer selection or a parallel episode refresh.
            if generation == seasonsLoadGeneration, autoSelectInitial,
               selectionGeneration == episodeLoadGeneration, isLoadingEpisodes {
                isLoadingEpisodes = false
            }
        }
        do {
            let response: SeasonsResponse
            if let fetchSeasons {
                response = try await fetchSeasons(seriesId)
            } else if coalescesMetadataRequest {
                response = try await MetadataRequestPool.shared.seasons(
                    seriesId: seriesId, libraryId: libraryId, posters: true
                )
            } else {
                response = try await SiloAPI.shared.seasons(seriesId: seriesId, libraryId: libraryId, posters: true)
            }
            guard !Task.isCancelled, generation == seasonsLoadGeneration else { return }
            ResponseCache.shared.set(response, for: CacheKey.itemSeasons(seriesId, libraryId: libraryId))
            let leftLibrary = seasons.contains { $0.seasonNumber == selectedSeason?.seasonNumber }
                && !response.seasons.contains { $0.seasonNumber == selectedSeason?.seasonNumber }
            let selectedFileless = EpisodeGapRules.selectsUnavailableSeason(library: seasons, selected: selectedSeason)
            let gainedSeason = selectedFileless
                ? response.seasons.first { $0.seasonNumber == selectedSeason?.seasonNumber }
                : nil
            seasons = response.seasons.sortedForDisplay()
            seasonsLoadState = .loaded
            if leftLibrary, let selectedSeason {
                // The selected season left the library (its files removed):
                // its episodes must not stay on screen, come back from the
                // page memory, or arrive from a read still under way.
                showUnavailableSeason(selectedSeason)
            } else if gainedSeason != nil {
                // A selected season the library had none of gained a file:
                // it now has episodes to show.
                selectedSeason = gainedSeason
            }
            // A selection made while this read was under way still gets the
            // gained season's episodes; a newer selection supersedes them.
            let gainedGeneration = episodeLoadGeneration
            // Without library seasons there is no picker: a season that left
            // the library or a fileless one, even one picked while this read
            // was under way, is no selection to keep.
            if seasons.isEmpty, selectionGeneration == episodeLoadGeneration || leftLibrary || selectedFileless,
               autoSelectInitial || detail?.type == "series" {
                episodeLoadGeneration += 1
                selectedSeason = nil
                episodes = []
                episodesBySeason = [:]
                loadedSeasonNumber = nil
                isLoadingEpisodes = false
                episodesLoadFailed = false
            }
            if autoSelectInitial, selectionGeneration == episodeLoadGeneration,
               let target = preferredInitialSeason(seasons: seasons) {
                openingSeasonNumber = target.seasonNumber
                #if !os(tvOS)
                startEpisodePagePrefetch(
                    seriesId: seriesId,
                    seasons: seasons,
                    selectedSeason: target
                )
                #endif
                await selectSeason(
                    target,
                    forceRefresh: true,
                    coalescesMetadataRequest: coalescesMetadataRequest,
                    fetchEpisodes: fetchEpisodes
                )
                if !Task.isCancelled, generation == seasonsLoadGeneration,
                   !episodesLoadFailed, loadedSeasonNumber == target.seasonNumber {
                    initialResumeSeasonNumber = nil
                }
            }
            if let gainedSeason, gainedGeneration == episodeLoadGeneration,
               selectedSeason?.seasonNumber == gainedSeason.seasonNumber {
                await loadEpisodes(
                    seriesId: seriesId,
                    seasonNumber: gainedSeason.seasonNumber,
                    coalescesMetadataRequest: coalescesMetadataRequest,
                    fetchEpisodes: fetchEpisodes
                )
            }
        } catch {
            guard !Task.isCancelled, generation == seasonsLoadGeneration else { return }
            seasonsLoadState = .failed
        }
    }

    #if !os(tvOS)
    /// Stop background season warming when its detail page leaves the screen.
    /// Unlike SwiftUI `.task`, this task has an explicit view-model lifetime.
    func stopEpisodePagePrefetch() {
        seasonEpisodePrefetchTask?.cancel()
        seasonEpisodePrefetchTask = nil
    }

    /// Warm cached pages synchronously and missing pages two at a time. The
    /// chosen season continues through `loadEpisodes` normally; everything
    /// else lands only in route memory + ResponseCache and never mutates the
    /// selected chip, painted episode list, or loading state.
    private func startEpisodePagePrefetch(
        seriesId: String,
        seasons: [Season],
        selectedSeason: Season
    ) {
        seasonEpisodePrefetchTask?.cancel()

        let selectedIndex = seasons.firstIndex(where: { $0.id == selectedSeason.id }) ?? 0
        let prioritized = seasons.enumerated()
            .filter { $0.element.seasonNumber != selectedSeason.seasonNumber }
            .sorted { lhs, rhs in
                abs(lhs.offset - selectedIndex) < abs(rhs.offset - selectedIndex)
            }
            .map(\.element)

        var missing: [Season] = []
        for season in prioritized {
            guard episodesBySeason[season.seasonNumber] == nil else { continue }
            let key = CacheKey.itemEpisodes(
                seriesId: seriesId,
                seasonNumber: season.seasonNumber,
                libraryId: libraryId
            )
            if let cached: EpisodesResponse = ResponseCache.shared.get(key) {
                episodesBySeason[season.seasonNumber] = cached.sortedEpisodes
            } else {
                missing.append(season)
            }
        }

        guard !missing.isEmpty else { return }
        seasonEpisodePrefetchTask = Task { [weak self, libraryId] in
            for batchStart in stride(from: 0, to: missing.count, by: 2) {
                guard !Task.isCancelled else { return }
                let batchEnd = min(batchStart + 2, missing.count)
                let batch = Array(missing[batchStart..<batchEnd])
                let fetched = await withTaskGroup(
                    of: (seasonNumber: Int, response: EpisodesResponse?).self
                ) { group in
                    for season in batch {
                        group.addTask {
                            // Through the pool, so a chip tap on a season still
                            // in flight joins this request instead of sending its own.
                            let response = try? await MetadataRequestPool.shared.episodes(
                                seriesId: seriesId,
                                seasonNumber: season.seasonNumber,
                                libraryId: libraryId
                            )
                            return (season.seasonNumber, response)
                        }
                    }

                    var results: [(Int, EpisodesResponse?)] = []
                    for await result in group {
                        results.append(result)
                    }
                    return results
                }

                guard !Task.isCancelled,
                      let self,
                      self.seriesContentId == seriesId else { return }

                for (seasonNumber, response) in fetched {
                    guard let response else { continue }
                    ResponseCache.shared.set(
                        response,
                        for: CacheKey.itemEpisodes(
                            seriesId: seriesId,
                            seasonNumber: seasonNumber,
                            libraryId: libraryId
                        )
                    )
                    if self.episodesBySeason[seasonNumber] == nil {
                        self.episodesBySeason[seasonNumber] = response.sortedEpisodes
                    }
                }
            }

            guard !Task.isCancelled, let self, self.seriesContentId == seriesId else { return }
            self.seasonEpisodePrefetchTask = nil
        }
    }
    #endif

    /// Season to auto-land on: the requested resume season, then one with an
    /// episode in progress, then the first partially watched season, then the
    /// first unplayed numbered season (Specials only once every numbered
    /// season is played), then the first season.
    func preferredInitialSeason(seasons: [Season]) -> Season? {
        if let initialResumeSeasonNumber,
           let requested = seasons.first(where: { $0.seasonNumber == initialResumeSeasonNumber }) {
            return requested
        }
        return seasons.preferredResumeSeason()
    }

    func selectSeason(
        _ season: Season,
        forceRefresh: Bool = false,
        coalescesMetadataRequest: Bool = true,
        fetchEpisodes: (@Sendable (String, Int) async throws -> EpisodesResponse)? = nil
    ) async {
        guard !Task.isCancelled else { return }
        // An explicit chip/page selection supersedes the one-shot resume intent.
        // Automatic hierarchy refreshes must retain it until the catalog succeeds.
        if !forceRefresh {
            initialResumeSeasonNumber = nil
            seasonChoiceGeneration += 1
        }
        if EpisodeGapRules.selectsUnavailableSeason(library: seasons, selected: season) {
            showUnavailableSeason(season)
            return
        }
        let fallbackSeasonNumber = loadedSeasonNumber ?? selectedSeason?.seasonNumber
        selectedSeason = season
        guard let seriesId = seriesContentId else { return }

        if !forceRefresh, let cached = episodesBySeason[season.seasonNumber] {
            // Invalidate any older in-flight request before publishing the
            // cached page. Otherwise it could finish later and replace this
            // selection with stale content.
            episodeLoadGeneration += 1
            #if os(tvOS)
            cancelDeferredEpisodePersonalListStateRefresh()
            #endif
            episodes = cached
            loadedSeasonNumber = season.seasonNumber
            isLoadingEpisodes = false
            episodesLoadFailed = false
            refreshOutdatedPage(seasonNumber: season.seasonNumber, fetchEpisodes: fetchEpisodes)
            return
        }

        await loadEpisodes(
            seriesId: seriesId,
            seasonNumber: season.seasonNumber,
            fallbackSeasonNumber: fallbackSeasonNumber,
            coalescesMetadataRequest: coalescesMetadataRequest,
            fetchEpisodes: fetchEpisodes
        )
    }

    /// Shows `season`, which the library has none of (a missing or upcoming
    /// season from the season picker, or one that left the library): it has
    /// no episodes to read, so none is read, its gap cards make up its rail,
    /// and no read under way can publish over it or roll it back.
    private func showUnavailableSeason(_ season: Season) {
        episodeLoadGeneration += 1
        #if os(tvOS)
        cancelDeferredEpisodePersonalListStateRefresh()
        #endif
        episodesBySeason[season.seasonNumber] = nil
        selectedSeason = season
        episodes = []
        loadedSeasonNumber = nil
        isLoadingEpisodes = false
        episodesLoadFailed = false
        failedEpisodeSeasonNumber = nil
    }

    /// Select the season that holds the episode to land on after the player
    /// closes, and return that episode. `nil` keeps the page's selection.
    func prepareSeriesPlaybackReturn(
        _ playback: SeriesPlaybackReturn,
        fetchEpisodes: (@Sendable (String, Int) async throws -> EpisodesResponse)? = nil
    ) async -> String? {
        guard detail?.type == "series", detail?.contentId == playback.seriesContentId else { return nil }
        if let contentId = playback.episodeToSelect(in: loadedSeriesEpisodes) { return contentId }

        let ordered = SeriesEpisodeWindow.orderedSeasons(seasons)
        guard let playedIndex = ordered.firstIndex(where: { $0.seasonNumber == playback.seasonNumber }) else {
            return nil
        }
        // An episode a multi-episode video plays (E16 of E15–E16) counts as
        // loaded when the row that plays it is.
        if loadedSeriesEpisodes.row(for: playback.episodeContentId) == nil {
            // Autoplay can carry playback into a season the page is not showing.
            guard await selectSeasonForPlaybackReturn(ordered[playedIndex], fetchEpisodes: fetchEpisodes) else {
                return nil
            }
            if let contentId = playback.episodeToSelect(in: loadedSeriesEpisodes) { return contentId }
        }
        guard playback.completed else { return nil }

        // A finished season finale continues with the next regular season.
        // After the last one, stay on the finished finale.
        guard let next = ordered[(playedIndex + 1)...].first(where: {
            $0.episodeCount > 0 && !($0.isSpecials == true || $0.seasonNumber == 0)
        }) else {
            return loadedSeriesEpisodes.row(for: playback.episodeContentId)?.contentId
        }
        guard await selectSeasonForPlaybackReturn(next, fetchEpisodes: fetchEpisodes),
              let first = episodes.first,
              first.seasonNumber == next.seasonNumber else { return nil }
        return first.contentId
    }

    /// Select `season` with its page already in hand. A forced `selectSeason`
    /// publishes nothing when a concurrent refresh supersedes its request,
    /// which would drop the return. Returns whether `season` is selected.
    private func selectSeasonForPlaybackReturn(
        _ season: Season,
        fetchEpisodes: (@Sendable (String, Int) async throws -> EpisodesResponse)?
    ) async -> Bool {
        guard let seriesId = seriesContentId else { return false }
        let choiceGeneration = seasonChoiceGeneration
        if currentEpisodePage(season.seasonNumber) == nil {
            let revision = episodePagesRevision
            let response: EpisodesResponse
            do {
                if let fetchEpisodes {
                    response = try await fetchEpisodes(seriesId, season.seasonNumber)
                } else {
                    response = try await MetadataRequestPool.shared.episodes(
                        seriesId: seriesId, seasonNumber: season.seasonNumber, libraryId: libraryId
                    )
                }
            } catch {
                return false
            }
            guard !Task.isCancelled, seriesContentId == seriesId else { return false }
            if currentEpisodePage(season.seasonNumber) == nil {
                storeEpisodePage(response, seriesId: seriesId, seasonNumber: season.seasonNumber, readAt: revision)
            }
            // The user chose a season while this page loaded; keep their choice.
            guard choiceGeneration == seasonChoiceGeneration else { return false }
        }
        // The page is in memory, so this publishes it synchronously.
        await selectSeason(season)
        return !Task.isCancelled && selectedSeason?.seasonNumber == season.seasonNumber
    }

    /// Episodes the Series page can select without loading another season.
    private var loadedSeriesEpisodes: [EpisodeListItem] {
        #if os(tvOS)
        seriesEpisodeWindow.episodes
        #else
        episodes
        #endif
    }

    #if os(tvOS)
    /// Apply a known episode route before the first Series render or fetch.
    /// A cold visit then requests this season directly; a warm visit paints it.
    func prepareInitialSeriesSeason(_ number: Int, seriesId: String) {
        episodeLoadGeneration += 1
        cancelDeferredEpisodePersonalListStateRefresh()
        initialResumeSeasonNumber = number
        seriesContentId = seriesId
        selectedSeason = seasons.first { $0.seasonNumber == number }
        let cached: EpisodesResponse? = ResponseCache.shared.get(
            CacheKey.itemEpisodes(seriesId: seriesId, seasonNumber: number, libraryId: libraryId)
        )
        if let page = episodesBySeason[number] ?? cached?.sortedEpisodes {
            episodesBySeason[number] = page
            episodes = page
            loadedSeasonNumber = number
            isLoadingEpisodes = false
        } else {
            episodes = []
            isLoadingEpisodes = true
        }
    }

    private(set) var seriesEpisodeWindow = SeriesEpisodeWindow(
        episodes: [], previousSeason: nil, nextSeason: nil
    )

    private func updateSeriesEpisodeWindow() {
        seriesEpisodeWindow = SeriesEpisodeWindow.snapshot(
            seasons: seasons, selected: selectedSeason?.seasonNumber, pages: episodesBySeason
        )
    }

    /// Crossing a loaded season boundary is synchronous. Invalidate older
    /// requests without starting another fetch or discarding the focused card.
    func activateLoadedSeriesEpisode(_ contentId: String) {
        guard let episode = seriesEpisodeWindow.episodes.first(where: { $0.contentId == contentId }) else { return }
        selectLoadedSeason(episode.seasonNumber)
    }

    /// Selects an already loaded season without activating any episode: a
    /// card of that season took focus (a gap card, or the active episode
    /// again after one), and season-level actions must act on its season.
    func selectLoadedSeason(_ seasonNumber: Int) {
        guard selectedSeason?.seasonNumber != seasonNumber,
              let season = seasons.first(where: { $0.seasonNumber == seasonNumber }),
              let page = episodesBySeason[seasonNumber] else { return }
        episodeLoadGeneration += 1
        seasonChoiceGeneration += 1
        cancelDeferredEpisodePersonalListStateRefresh()
        selectedSeason = season
        episodes = page
        loadedSeasonNumber = season.seasonNumber
        isLoadingEpisodes = false
        episodesLoadFailed = false
        failedEpisodeSeasonNumber = nil
        refreshOutdatedPage(seasonNumber: seasonNumber)
    }
    #endif

    func loadEpisodes(
        seriesId: String,
        seasonNumber: Int,
        refreshFavoriteStates: Bool = true,
        fallbackSeasonNumber: Int? = nil,
        coalescesMetadataRequest: Bool = true,
        fetchEpisodes: (@Sendable (String, Int) async throws -> EpisodesResponse)? = nil
    ) async {
        guard !Task.isCancelled else { return }
        #if os(tvOS)
        cancelDeferredEpisodePersonalListStateRefresh()
        #endif
        episodeLoadGeneration += 1
        let generation = episodeLoadGeneration
        let translationPublications = translatedEpisodePublications[seasonNumber, default: 0]
        let revision = episodePagesRevision
        episodesLoadFailed = false
        failedEpisodeSeasonNumber = nil
        defer {
            if generation == episodeLoadGeneration { isLoadingEpisodes = false }
        }
        let key = CacheKey.itemEpisodes(seriesId: seriesId, seasonNumber: seasonNumber, libraryId: libraryId)

        // Hydrate this page from either route memory or ResponseCache, then
        // refresh silently. Never leave the previous season's rows under a
        // newly-selected chip.
        var cachedEpisodes = episodesBySeason[seasonNumber]
        if cachedEpisodes == nil,
           let cached: EpisodesResponse = ResponseCache.shared.get(key) {
            let sorted = cached.sortedEpisodes
            episodesBySeason[seasonNumber] = sorted
            cachedEpisodes = sorted
        }

        let shouldPublish = selectedSeason == nil || selectedSeason?.seasonNumber == seasonNumber
        if shouldPublish, let cachedEpisodes {
            episodes = cachedEpisodes
            loadedSeasonNumber = seasonNumber
            isLoadingEpisodes = false
        } else if shouldPublish {
            episodes = []
            isLoadingEpisodes = true
        }

        do {
            let response: EpisodesResponse
            if let fetchEpisodes {
                response = try await fetchEpisodes(seriesId, seasonNumber)
            } else if coalescesMetadataRequest {
                response = try await MetadataRequestPool.shared.episodes(
                    seriesId: seriesId,
                    seasonNumber: seasonNumber,
                    libraryId: libraryId
                )
            } else {
                response = try await SiloAPI.shared.episodes(
                    seriesId: seriesId,
                    seasonNumber: seasonNumber,
                    libraryId: libraryId
                )
            }
            guard !Task.isCancelled, generation == episodeLoadGeneration else { return }
            // A translated read of this page published meanwhile is newer.
            let isSuperseded = translatedEpisodePublications[seasonNumber, default: 0] != translationPublications
            if !isSuperseded {
                storeEpisodePage(response, seriesId: seriesId, seasonNumber: seasonNumber, readAt: revision)
            }
            if selectedSeason == nil || selectedSeason?.seasonNumber == seasonNumber {
                if !isSuperseded, let page = episodesBySeason[seasonNumber] { episodes = page }
                loadedSeasonNumber = seasonNumber
                isLoadingEpisodes = false
            }
        } catch {
            guard !Task.isCancelled, generation == episodeLoadGeneration else { return }
            episodesLoadFailed = true
            failedEpisodeSeasonNumber = seasonNumber
            if selectedSeason == nil || selectedSeason?.seasonNumber == seasonNumber {
                if cachedEpisodes == nil,
                   let fallbackSeasonNumber,
                   let fallbackEpisodes = episodesBySeason[fallbackSeasonNumber],
                   let fallbackSeason = seasons.first(where: {
                       $0.seasonNumber == fallbackSeasonNumber
                   }) {
                    selectedSeason = fallbackSeason
                    episodes = fallbackEpisodes
                    loadedSeasonNumber = fallbackSeasonNumber
                }
                isLoadingEpisodes = false
            }
        }

        if refreshFavoriteStates,
           generation == episodeLoadGeneration,
           (selectedSeason?.seasonNumber == seasonNumber || selectedSeason == nil) {
            let loadedEpisodes = episodesBySeason[seasonNumber] ?? episodes
            #if os(tvOS)
            if detail?.type != "series" {
                scheduleEpisodePersonalListStateRefresh(
                    for: loadedEpisodes,
                    episodeLoadGeneration: generation
                )
            }
            #else
            await refreshEpisodePersonalListStates(for: loadedEpisodes)
            #endif
        }
    }

    #if os(tvOS)
    /// Series needs personal-list state for the card whose context menu can open.
    /// Loading a long season must not start one request per episode.
    func refreshSeriesEpisodePersonalLists(contentId: String) async {
        let mutationVersion = episodePersonalListMutationVersions[contentId, default: 0]
        let owner = await currentPersonalStateOwner()
        let api = SiloAPI.shared.apiV2Client
        do {
            // Episodes carry `user_data` but no `user_state`, so each card
            // still reads its two memberships.
            async let favorite = api.personalMembership(id: contentId, watchlist: false, auth: owner)
            async let watchlist = api.personalMembership(id: contentId, watchlist: true, auth: owner)
            let state = try await (favorite, watchlist)
            guard !Task.isCancelled,
                  episodePersonalListMutationVersions[contentId, default: 0] == mutationVersion else { return }
            episodeFavoriteStates[contentId] = state.0
            episodeWatchlistStates[contentId] = state.1
        } catch {
            // Preserve the last known value on a transient failure.
        }
    }

    private func scheduleEpisodePersonalListStateRefresh(
        for episodes: [EpisodeListItem],
        episodeLoadGeneration: Int
    ) {
        guard !episodes.isEmpty else { return }

        episodePersonalListRefreshTask = Task(priority: .utility) { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1_100))
            guard !Task.isCancelled,
                  let self,
                  self.episodeLoadGeneration == episodeLoadGeneration else { return }

            await self.refreshEpisodePersonalListStates(for: episodes)
            guard !Task.isCancelled,
                  self.episodeLoadGeneration == episodeLoadGeneration else { return }
            self.episodePersonalListRefreshTask = nil
        }
    }

    func cancelDeferredEpisodePersonalListStateRefresh() {
        episodePersonalListRefreshTask?.cancel()
        episodePersonalListRefreshTask = nil
        episodePersonalListRefreshGeneration += 1
    }
    #endif

    private func refreshEpisodePersonalListStates(for episodes: [EpisodeListItem]) async {
        let maxConcurrent = 6
        episodePersonalListRefreshGeneration += 1
        let generation = episodePersonalListRefreshGeneration
        let mutationVersionsAtStart = episodePersonalListMutationVersions
        let owner = await currentPersonalStateOwner()
        let api = SiloAPI.shared.apiV2Client
        var states: [String: (favorite: Bool?, watchlist: Bool?)] = [:]

        // Query in small batches so a long season cannot fan out an
        // unbounded number of requests against the server.
        for batchStart in stride(from: 0, to: episodes.count, by: maxConcurrent) {
            guard !Task.isCancelled,
                  generation == episodePersonalListRefreshGeneration else { return }
            let batchEnd = min(batchStart + maxConcurrent, episodes.count)
            let batch = Array(episodes[batchStart..<batchEnd])
            let batchStates = await withTaskGroup(of: (String, Bool?, Bool?).self) { group in
                for episode in batch {
                    group.addTask {
                        async let isFavorite = try? api.personalMembership(
                            id: episode.contentId, watchlist: false, auth: owner
                        )
                        async let inWatchlist = try? api.personalMembership(
                            id: episode.contentId, watchlist: true, auth: owner
                        )
                        return await (episode.contentId, isFavorite, inWatchlist)
                    }
                }

                var results: [String: (favorite: Bool?, watchlist: Bool?)] = [:]
                for await (contentId, isFavorite, inWatchlist) in group {
                    results[contentId] = (isFavorite, inWatchlist)
                }
                return results
            }
            guard !Task.isCancelled,
                  generation == episodePersonalListRefreshGeneration else { return }
            states.merge(batchStates) { _, refreshed in refreshed }
        }

        let currentIds = Set(self.episodes.map(\.contentId))
        guard generation == episodePersonalListRefreshGeneration,
              currentIds == Set(episodes.map(\.contentId)) else { return }

        var mergedStates = episodeFavoriteStates.filter { currentIds.contains($0.key) }
        var mergedWatchlistStates = episodeWatchlistStates.filter { currentIds.contains($0.key) }
        for (contentId, state) in states {
            guard episodePersonalListMutationVersions[contentId]
                    == mutationVersionsAtStart[contentId] else { continue }
            if let favorite = state.favorite { mergedStates[contentId] = favorite }
            if let watchlist = state.watchlist { mergedWatchlistStates[contentId] = watchlist }
        }
        episodeFavoriteStates = mergedStates
        episodeWatchlistStates = mergedWatchlistStates
    }

    // MARK: - User Actions

    /// Owner for this page's membership reads and writes: the one captured
    /// when the detail load began, or the current one before any load.
    private func currentPersonalStateOwner() async -> CapturedOrdinaryRequestAuth? {
        if let personalStateOwner { return personalStateOwner }
        return await TokenStore.shared.captureOrdinaryRequestAuth()
    }

    /// Sends one favorite, watchlist or watched change under the page owner.
    /// Only `.applied` means the server took it; nothing is ever re-sent.
    private func dispatchPersonalState(
        _ target: PersonalStateTarget,
        contentId: String,
        to included: Bool
    ) async -> PersonalStateOutcome {
        let owner = await currentPersonalStateOwner()
        return await PersonalStateSync.outcome {
            guard let owner else { throw HTTPError.requestIdentityChanged }
            try await PersonalStateSync.set(target, contentId: contentId, to: included, owner: owner)
        }
    }

    func toggleFavorite() async {
        guard let contentId = detail?.contentId else { return }
        userStateMutationGeneration += 1
        let requested = !isFavorite
        isFavorite = requested
        writeBackUserState(contentId: contentId)
        let outcome = await dispatchPersonalState(.favorite, contentId: contentId, to: requested)
        if outcome == .applied {
            invalidateRelatedCaches(contentId: contentId)
        } else {
            if isFavorite == requested { isFavorite = !requested }
            ResponseCache.shared.remove(CacheKey.itemUserState(contentId))
            personalStateNotice = PersonalStateNotice(outcome)
        }
    }

    func toggleWatchlist() async {
        guard let contentId = detail?.contentId else { return }
        userStateMutationGeneration += 1
        let requested = !inWatchlist
        inWatchlist = requested
        writeBackUserState(contentId: contentId)
        let outcome = await dispatchPersonalState(.watchlist, contentId: contentId, to: requested)
        if outcome == .applied {
            invalidateRelatedCaches(contentId: contentId)
        } else {
            if inWatchlist == requested { inWatchlist = !requested }
            ResponseCache.shared.remove(CacheKey.itemUserState(contentId))
            personalStateNotice = PersonalStateNotice(outcome)
        }
    }

    /// Marks or clears Not interested on this movie or series.
    func toggleNotInterested() async {
        guard let contentId = detail?.contentId, let current = isNotInterested else { return }
        userStateMutationGeneration += 1
        let requested = !current
        isNotInterested = requested
        let outcome = await dispatchPersonalState(.notInterested, contentId: contentId, to: requested)
        if outcome == .applied {
            NotInterestedSync.applied(contentId: contentId, marked: requested)
        } else {
            if isNotInterested == requested { isNotInterested = current }
            personalStateNotice = PersonalStateNotice(outcome)
        }
    }

    /// Whether this page offers the viewer's own rating: a loaded movie or
    /// series page, not the card's provisional copy.
    var canRate: Bool {
        guard let detail, !isDetailProvisional else { return false }
        return SiloMediaType.isMovieLibrary(detail.type) || SiloMediaType.isSeries(detail.type)
    }

    /// Sets the viewer's rating of this movie or series to `score` (1 to 10,
    /// stars times two), or removes it when `score` is nil or 0. Values above
    /// 10 are sent as 10.
    ///
    /// `userRating` changes at once. Writes go out one at a time: a value
    /// chosen while one is in flight replaces any queued value and is sent
    /// when that write answers, unless it equals what the server just
    /// accepted. A value equal to the confirmed one sends nothing. On a
    /// failed or unanswered write `userRating` returns to the last confirmed
    /// value, any queued value is dropped, and `personalStateNotice` is set.
    /// A detail load that began before the change cannot overwrite it.
    ///
    /// Returns when this call's write and any value queued behind it have
    /// answered, or at once when the value only joined the queue.
    /// `send` replaces the network write in tests.
    func setRating(
        _ score: Int?,
        send: ((_ contentId: String, _ score: Int?) async -> PersonalStateOutcome)? = nil
    ) async {
        guard canRate, let contentId = detail?.contentId else { return }
        let requested = score.flatMap { $0 > 0 ? min($0, 10) : nil }
        ratingMutationGeneration += 1
        ratedContentId = contentId
        userRating = requested
        writeBackRating(requested, contentId: contentId)
        if ratingWrites[contentId] != nil {
            ratingWrites[contentId] = QueuedRating(score: requested)
            return
        }
        ratingWrites[contentId] = QueuedRating(score: nil, isEmpty: true)
        defer { ratingWrites[contentId] = nil }

        var next = requested
        while true {
            if next != confirmedUserRating {
                let outcome: PersonalStateOutcome
                if let send {
                    outcome = await send(contentId, next)
                } else {
                    outcome = await dispatchRating(contentId: contentId, score: next)
                }
                guard detail?.contentId == contentId else {
                    // The page moved to another item; its state is not ours.
                    // Applied or not, drop that item's cached detail, which
                    // still holds the optimistic rating.
                    invalidateRelatedCaches(contentId: contentId)
                    return
                }
                guard outcome == .applied else {
                    // Nothing after the last confirmed value is shown as saved.
                    userRating = confirmedUserRating
                    writeBackRating(confirmedUserRating, contentId: contentId)
                    personalStateNotice = PersonalStateNotice(outcome)
                    return
                }
                confirmedUserRating = next
                // A load that began before the server accepted this value
                // must not land the older one over it.
                ratingMutationGeneration += 1
                invalidateRelatedCaches(contentId: contentId)
            }
            guard let queued = ratingWrites[contentId], !queued.isEmpty else { return }
            ratingWrites[contentId] = QueuedRating(score: nil, isEmpty: true)
            next = queued.score
        }
    }

    private func dispatchRating(contentId: String, score: Int?) async -> PersonalStateOutcome {
        let owner = await currentPersonalStateOwner()
        return await PersonalStateSync.outcome {
            guard let owner else { throw HTTPError.requestIdentityChanged }
            try await PersonalStateSync.setRating(contentId: contentId, to: score, owner: owner)
        }
    }

    /// Takes the server's rating from a loaded or cached detail. Callers
    /// skip it while a rating change is newer than the payload.
    private func seedUserRating(from item: ItemDetail) {
        guard ratingWrites[item.contentId] == nil else { return }
        userRating = item.userRating
        confirmedUserRating = item.userRating
        ratedContentId = nil
    }

    /// `item` with this page's rating, when the rating changed here after
    /// the payload could have been read.
    private func carryingPageRating(_ item: ItemDetail) -> ItemDetail {
        guard ratedContentId == item.contentId, item.userRating != userRating else { return item }
        var item = item
        item.userRating = userRating
        return item
    }

    /// Keeps the cached detail in step with the page, so reopening it inside
    /// the cache window shows the same rating before the server answers.
    private func writeBackRating(_ score: Int?, contentId: String) {
        ResponseCache.shared.update(CacheKey.itemDetail(contentId, libraryId: libraryId), as: ItemDetail.self) {
            $0.userRating = score
        }
    }

    /// Mark the detail item (and, for series/seasons, its leaf episodes)
    /// as watched or unwatched through POST / DELETE
    /// `/api/v2/watched/{id}`; the server resolves the targets.
    ///
    /// A detail load that may have read `played` before this change cannot
    /// revert it. A load that began before the server confirmed skips its
    /// watched write if it lands afterwards, and the confirmed value is
    /// re-asserted over a load that landed while the write was in flight.
    func toggleWatched(
        send: ((_ contentId: String, _ watched: Bool) async -> PersonalStateOutcome)? = nil
    ) async {
        // A second tap before the first is answered can't be sent, and would
        // keep a refused first one from being undone.
        guard let contentId = detail?.contentId, contentId != watchedToggleInFlight else { return }
        watchedToggleInFlight = contentId
        userStateMutationGeneration += 1
        watchedToggleGeneration += 1
        let toggleGeneration = watchedToggleGeneration
        let requested = !isWatched
        isWatched = requested
        let outcome: PersonalStateOutcome
        if let send {
            outcome = await send(contentId, requested)
        } else {
            outcome = await dispatchPersonalState(.watched, contentId: contentId, to: requested)
        }
        if watchedToggleInFlight == contentId { watchedToggleInFlight = nil }
        if outcome == .applied {
            if detail?.contentId == contentId, toggleGeneration == watchedToggleGeneration {
                userStateMutationGeneration += 1
                isWatched = requested
            }
            let isSeries = detail?.type == "series" && detail?.contentId == contentId
            invalidateRelatedCaches(contentId: contentId)
            if isSeries {
                await refreshWatchedSeries(seriesId: contentId)
            } else if let detail, detail.contentId == contentId {
                // The row's watched badges include this movie.
                refreshBoxSet(for: detail)
            }
        } else {
            if toggleGeneration == watchedToggleGeneration, isWatched == requested {
                isWatched = !requested
            }
            personalStateNotice = PersonalStateNotice(outcome)
        }
    }

    /// Capture the menu's season rather than consulting selection after the
    /// request: the user can keep browsing while a watched update is in flight.
    func setSeasonWatched(_ season: Season, played: Bool) async -> PersonalStateOutcome {
        guard let seriesId = seriesContentId, !isUpdatingEpisodeWatched else { return .skipped }
        isUpdatingEpisodeWatched = true
        defer { isUpdatingEpisodeWatched = false }
        let outcome = await dispatchPersonalState(.watched, contentId: season.contentId, to: played)
        guard outcome == .applied else { return outcome }
        invalidateRelatedCaches(contentId: season.contentId, seriesId: seriesId)
        await refreshWatchedSeason(
            seriesId: seriesId,
            seasonNumber: season.seasonNumber
        )
        return .applied
    }

    func setEpisodeWatched(contentId: String, played: Bool, seasonNumber: Int? = nil) async -> PersonalStateOutcome {
        guard !isUpdatingEpisodeWatched else { return .skipped }
        isUpdatingEpisodeWatched = true
        defer { isUpdatingEpisodeWatched = false }
        let seriesId = seriesContentId
        let affectedSeasonNumber = seasonNumber
            ?? episodesBySeason.values.lazy.flatMap { $0 }.first { $0.contentId == contentId }?.seasonNumber
            ?? selectedSeason?.seasonNumber
        let outcome = await dispatchPersonalState(.watched, contentId: contentId, to: played)
        guard outcome == .applied else { return outcome }
        if contentId == detail?.contentId {
            userStateMutationGeneration += 1
            watchedToggleGeneration += 1
            isWatched = played
        }
        invalidateRelatedCaches(contentId: contentId, seriesId: seriesId)
        if let seriesId, let affectedSeasonNumber {
            await refreshWatchedSeason(
                seriesId: seriesId,
                seasonNumber: affectedSeasonNumber
            )
        }
        return .applied
    }

    /// A series change reaches every season. Outdate the other seasons' pages
    /// and drop their cached reads so whichever loads them next (a chip tap,
    /// the iOS page prefetch, the tvOS rail's neighbour load) fetches the new
    /// state, then refresh the selected season like a season change.
    private func refreshWatchedSeries(seriesId: String) async {
        guard seriesContentId == seriesId, !Task.isCancelled,
              let selectedNumber = selectedSeason?.seasonNumber else { return }
        invalidateEpisodePages(seriesId: seriesId, keeping: selectedNumber)
        await refreshWatchedSeason(seriesId: seriesId, seasonNumber: selectedNumber)
    }

    func invalidateEpisodePages(seriesId: String, keeping selectedNumber: Int?) {
        #if !os(tvOS)
        // A page read before the write must not land after this refresh.
        stopEpisodePagePrefetch()
        #endif
        for season in seasons where season.seasonNumber != selectedNumber {
            ResponseCache.shared.remove(CacheKey.itemEpisodes(
                seriesId: seriesId, seasonNumber: season.seasonNumber, libraryId: libraryId
            ))
        }
        #if os(tvOS)
        // The rail shows these pages side by side. Without one, its cards
        // vanish or move under the focused card.
        outdateEpisodePages(seasons.map(\.seasonNumber))
        #else
        episodesBySeason = episodesBySeason.filter { $0.key == selectedNumber }
        #endif
    }

    #if os(tvOS)
    private func outdateEpisodePages(_ seasonNumbers: [Int]) {
        // Restarts the rail's neighbour load, cancelling any read begun before the write.
        episodePagesRevision &+= 1
        for number in seasonNumbers { outdatedEpisodePages[number] = episodePagesRevision }
    }
    #endif

    #if os(iOS)
    func reloadAfterCuration(
        contentId: String,
        fetchDetail: (@Sendable (String) async throws -> ItemDetail)? = nil,
        fetchSeasons: (@Sendable (String) async throws -> SeasonsResponse)? = nil,
        fetchEpisodes: (@Sendable (String, Int) async throws -> EpisodesResponse)? = nil
    ) async {
        // A missing or upcoming season has no episodes to read.
        let selected = seriesContentId == contentId ? reloadSeasonNumber : nil
        if seriesContentId == contentId {
            episodeLoadGeneration += 1
            invalidateEpisodePages(seriesId: contentId, keeping: nil)
        }
        let selectionGeneration = episodeLoadGeneration
        await loadDetail(contentId: contentId, preserveSeasonSelection: true, coalescesMetadataRequests: false,
                         fetchDetail: fetchDetail, fetchSeasons: fetchSeasons, fetchEpisodes: fetchEpisodes)
        // Preserving a season refreshes its heading only. Fetch its rows too,
        // unless a later selection or refresh has already taken ownership.
        guard let selected, seriesContentId == contentId, selectionGeneration == episodeLoadGeneration,
              reloadSeasonNumber == selected, !Task.isCancelled else { return }
        await loadEpisodes(seriesId: contentId, seasonNumber: selected, refreshFavoriteStates: false,
                           coalescesMetadataRequest: false, fetchEpisodes: fetchEpisodes)
    }
    #endif

    private func refreshWatchedSeason(seriesId: String, seasonNumber: Int) async {
        guard seriesContentId == seriesId, !Task.isCancelled else { return }
        #if !os(tvOS)
        stopEpisodePagePrefetch()
        #endif
        // A cached offscreen page must not resurrect its old checkmarks when
        // the user returns. The visible page remains painted until refreshed.
        if selectedSeason?.seasonNumber == seasonNumber {
            episodeLoadGeneration += 1
        }
        #if os(tvOS)
        outdateEpisodePages([seasonNumber])
        #else
        episodesBySeason[seasonNumber] = nil
        #endif
        await loadSeasons(
            seriesId: seriesId,
            autoSelectInitial: false,
            coalescesMetadataRequest: false
        )
        guard seriesContentId == seriesId, !Task.isCancelled else { return }
        if let selectedId = selectedSeason?.id,
           let refreshed = seasons.first(where: { $0.id == selectedId }) {
            selectedSeason = refreshed
        }
        if seasonsLoadState == .loaded, detail?.type == "series" {
            let nonemptySeasons = seasons.filter { $0.episodeCount > 0 }
            isWatched = !nonemptySeasons.isEmpty
                && nonemptySeasons.allSatisfy { $0.userData?.played == true }
        }
        // A season that left the library in this refresh has none to read.
        if selectedSeason?.seasonNumber == seasonNumber,
           !EpisodeGapRules.selectsUnavailableSeason(library: seasons, selected: selectedSeason) {
            // The watched change dropped this page's cache entry, and the
            // request pool keeps reads from before that apart. The Apple TV
            // rail can share this read when focus crosses into another season.
            await loadEpisodes(seriesId: seriesId, seasonNumber: seasonNumber, refreshFavoriteStates: false)
        }
    }

    /// The series whose seasons and episodes this page loads.
    var loadedSeriesContentId: String? { seriesContentId }

    /// Taken before the description translator re-reads a season page, so
    /// ``publishTranslatedEpisodes(_:seriesId:seasonNumber:readGeneration:)``
    /// can tell whether a newer load started while the read was in flight.
    var episodeReadGeneration: Int { episodeLoadGeneration &+ episodePagesRevision }

    /// Publish a season page the description translator re-read, without the
    /// loading or error states a visible refresh shows. Returns false, and
    /// publishes nothing, when an episode load or a watched refresh started
    /// after the read began: that load owns the page and carries newer
    /// personal state. The generation is not bumped, since it also gates
    /// season selection and hierarchy loads already in flight.
    func publishTranslatedEpisodes(
        _ response: EpisodesResponse,
        seriesId: String,
        seasonNumber: Int,
        readGeneration: Int
    ) -> Bool {
        guard seriesContentId == seriesId, episodeReadGeneration == readGeneration else { return false }
        translatedEpisodePublications[seasonNumber, default: 0] += 1
        storeEpisodePage(response, seriesId: seriesId, seasonNumber: seasonNumber, readAt: episodePagesRevision)
        guard selectedSeason?.seasonNumber == seasonNumber else { return true }
        episodes = response.sortedEpisodes
        loadedSeasonNumber = seasonNumber
        isLoadingEpisodes = false
        episodesLoadFailed = false
        return true
    }

    func setEpisodeFavorite(contentId: String, isFavorite: Bool) async -> PersonalStateOutcome {
        let outcome = await dispatchPersonalState(.favorite, contentId: contentId, to: isFavorite)
        guard outcome == .applied else { return outcome }
        if contentId == detail?.contentId {
            userStateMutationGeneration += 1
            self.isFavorite = isFavorite
            writeBackUserState(contentId: contentId)
        } else {
            // Reload combined user state on the next visit rather than
            // writing a potentially stale sibling flag to the cache.
            ResponseCache.shared.remove(CacheKey.itemUserState(contentId))
        }
        episodePersonalListMutationVersions[contentId, default: 0] += 1
        episodeFavoriteStates[contentId] = isFavorite
        invalidateRelatedCaches(contentId: contentId)
        return .applied
    }

    func setEpisodeWatchlist(contentId: String, inWatchlist: Bool) async -> PersonalStateOutcome {
        let outcome = await dispatchPersonalState(.watchlist, contentId: contentId, to: inWatchlist)
        guard outcome == .applied else { return outcome }
        if contentId == detail?.contentId {
            userStateMutationGeneration += 1
            self.inWatchlist = inWatchlist
            writeBackUserState(contentId: contentId)
        } else {
            ResponseCache.shared.remove(CacheKey.itemUserState(contentId))
        }
        episodePersonalListMutationVersions[contentId, default: 0] += 1
        episodeWatchlistStates[contentId] = inWatchlist
        invalidateRelatedCaches(contentId: contentId)
        return .applied
    }

    private func writeBackUserState(contentId: String) {
        ResponseCache.shared.set(
            UserItemState(isFavorite: isFavorite, inWatchlist: inWatchlist),
            for: CacheKey.itemUserState(contentId)
        )
    }

    /// Tell adjacent caches that a mutation invalidated derived state
    /// (e.g. parent series progress when a child episode is marked
    /// watched), through the same `PersonalStateSync.invalidateItemState`
    /// the card watched toggle uses. The next visit fetches fresh; painted content
    /// keeps showing in the meantime via the existing `detail` binding. An
    /// episode page's series is the fallback parent.
    /// The shared call also makes a mounted Home re-read its Continue
    /// Watching and Next Up rows.
    private func invalidateRelatedCaches(contentId: String, seriesId: String? = nil) {
        PersonalStateSync.invalidateItemState(contentId: contentId, seriesId: seriesId ?? detail?.seriesId)
    }
}

/// Failures raised by the view model's own coordinator wiring rather than by
/// the API layer.
enum ItemDetailViewModelError: LocalizedError {
    case noItemLoaded

    var errorDescription: String? {
        switch self {
        case .noItemLoaded:
            return AppLanguage.string(.detailErrorNoItemLoaded)
        }
    }
}

/// A rating chosen while an earlier write for the same item is in flight.
/// `isEmpty` means nothing is queued; otherwise `score` is the value to send
/// next, where nil removes the rating.
private struct QueuedRating {
    var score: Int?
    var isEmpty = false
}

/// User-state pair cached alongside an item detail so a returning view
/// renders the correct favorite / watchlist buttons before the detail
/// read returns its `user_state`.
struct UserItemState {
    let isFavorite: Bool
    let inWatchlist: Bool
}

private extension EpisodesResponse {
    var sortedEpisodes: [EpisodeListItem] {
        episodes.sorted { $0.episodeNumber < $1.episodeNumber }
    }
}

private extension WatchDetail {
    /// Whether this cached answer has every file the newer `item` lists, with
    /// the same tracks. One from before a file or track was added would hide
    /// it.
    func knowsTracks(of item: ItemDetail) -> Bool {
        (item.versions ?? []).allSatisfy { version in
            versions.contains {
                $0.fileId == version.fileId && $0.audioTracks == version.audioTracks
                    && $0.subtitleTracks == version.subtitleTracks
            }
        }
    }
}

extension ItemDetail {
    /// Whether `/watch` adds versions and tracks to this item's page. Series,
    /// seasons and episodes carry theirs on the episode rows instead.
    var supportsPlaybackMetadata: Bool {
        type != "series" && type != "season" && type != "episode"
    }

    /// The versions a detail page lists once `/watch` answers. `/watch`
    /// answers every version the profile can play, while a catalog read
    /// made with a library lists only that library's when the server scopes
    /// versions to the library. The catalog decides which files are listed;
    /// `/watch` supplies their fields. Without a catalog list, every `/watch`
    /// version is listed.
    func listedVersions(from watchVersions: [FileVersion]) -> [FileVersion] {
        guard let versions, !versions.isEmpty else { return watchVersions }
        let listed = Set(versions.map(\.fileId))
        let scoped = watchVersions.filter { listed.contains($0.fileId) }
        return scoped.isEmpty ? versions : scoped
    }

    /// This catalog payload, marked as knowing which subtitle Auto plays only
    /// if `/watch` settled that for `other` and everything it depends on is the
    /// same: the subtitle settings and each file's audio language.
    func keepingSubtitlePreview(of other: ItemDetail?) -> ItemDetail {
        var item = self
        item.hasWatchDetailSubtitlePolicy = false
        guard let other, other.hasWatchDetailSubtitlePolicy == true,
              effectiveSubtitleLanguage == other.effectiveSubtitleLanguage,
              effectiveSubtitleMode == other.effectiveSubtitleMode,
              effectiveShowForcedSubtitles == other.effectiveShowForcedSubtitles,
              effectiveSubtitleTrackSignature == other.effectiveSubtitleTrackSignature,
              (versions ?? []).allSatisfy({ version in
                  guard let known = other.versions?.first(where: { $0.fileId == version.fileId }) else { return true }
                  return known.effectiveAudioLanguage == version.effectiveAudioLanguage
              }) else { return item }
        item.hasWatchDetailSubtitlePolicy = true
        return item
    }

    /// This catalog payload with the playback-only fields of `watchDetail`
    /// folded in, as a detail page shows it once `/watch` answers.
    func applyingPlaybackMetadata(_ watchDetail: WatchDetail) -> ItemDetail {
        ItemDetail(
            contentId: contentId,
            type: type,
            status: status,
            title: title,
            sortTitle: sortTitle,
            originalTitle: originalTitle,
            originalLanguage: originalLanguage,
            showStatus: showStatus,
            year: year,
            overview: overview,
            tagline: tagline,
            runtime: runtime,
            contentRating: contentRating,
            advisoryAge: advisoryAge,
            advisorySource: advisorySource,
            genres: genres,
            ratingImdb: ratingImdb,
            ratingTmdb: ratingTmdb,
            ratingRtCritic: ratingRtCritic,
            ratingRtAudience: ratingRtAudience,
            ratings: ratings,
            imdbId: imdbId,
            tmdbId: tmdbId,
            tvdbId: tvdbId,
            cast: cast,
            crew: crew,
            studios: studios,
            networks: networks,
            countries: countries,
            releaseDate: releaseDate,
            firstAirDate: firstAirDate,
            lastAirDate: lastAirDate,
            posterIsEpisodeStill: posterIsEpisodeStill,
            backdropIsEpisodeStill: backdropIsEpisodeStill,
            posterUrl: posterUrl,
            posterThumbhash: posterThumbhash,
            backdropUrl: backdropUrl,
            backdropThumbhash: backdropThumbhash,
            seriesPosterUrl: seriesPosterUrl,
            seriesPosterThumbhash: seriesPosterThumbhash,
            seriesBackdropUrl: seriesBackdropUrl,
            seriesBackdropThumbhash: seriesBackdropThumbhash,
            seasonPosterUrl: seasonPosterUrl,
            seasonPosterThumbhash: seasonPosterThumbhash,
            logoUrl: logoUrl,
            seasonCount: seasonCount,
            seriesId: seriesId,
            seriesTitle: seriesTitle,
            seasonNumber: seasonNumber,
            episodeNumber: episodeNumber,
            episodeCount: episodeCount,
            airDate: airDate,
            airTime: airTime,
            airTimezone: airTimezone,
            folderPaths: folderPaths,
            lockedFields: lockedFields,
            episodeLabels: episodeLabels,
            isSpecials: isSpecials,
            userData: userData,
            versions: listedVersions(from: watchDetail.versions),
            playbackVariants: playbackVariants,
            subtitles: watchDetail.subtitles,
            intro: watchDetail.intro,
            credits: watchDetail.credits,
            effectiveSubtitleLanguage: watchDetail.effectiveSubtitleLanguage,
            hasWatchDetailSubtitlePolicy: true,
            effectiveSubtitleMode: watchDetail.effectiveSubtitleMode,
            effectiveShowForcedSubtitles: watchDetail.effectiveShowForcedSubtitles,
            effectiveSubtitleTrackSignature: watchDetail.effectiveSubtitleTrackSignature,
            overlaySummary: overlaySummary,
            audiobook: audiobook,
            pendingTranslationLanguage: pendingTranslationLanguage,
            // Catalog-only fields: the watch detail knows nothing about
            // them, so they must be carried across or the trailers rail
            // would disappear the moment enrichment succeeds.
            videos: videos,
            extras: extras,
            machineTranslatedFields: machineTranslatedFields,
            themes: themes,
            userRating: userRating
        )
    }
}
