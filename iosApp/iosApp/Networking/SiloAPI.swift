import Foundation

/// Native Swift facade over the Silo REST API.
///
/// All HTTP goes through ``HTTPClient/shared``; session state lives in
/// ``TokenStore/shared``. See ``HTTPClient`` for auth header injection and
/// 401 refresh semantics.
actor SiloAPI {
    static let shared = SiloAPI()

    // The setting stores each have a different transport, but share this facade.
    var contractFlights: [SettingsContractRead] = []

    /// Non-private so playback can build media requests on the same transport.
    let http: HTTPClient
    private let tokenStore: TokenStore
    /// The one v2 client for this facade, built from the same injected
    /// transport and token store. `nonisolated` so callers outside the
    /// actor can use `SiloAPI.shared.apiV2Client` without a hop.
    nonisolated let apiV2Client: APIv2Client
    /// Test seam: runs inside ``requireCurrentOwner(_:)`` after a read
    /// finishes and before its owner is rechecked, so a test can switch the
    /// profile after the round trip. Production leaves it `nil`.
    private let ownerRecheckBarrier: (@Sendable () async -> Void)?
    /// Test seam for artwork sizing; production reads
    /// `ImageSizeCapability.shared`, which itself probes through `SiloAPI.shared`.
    private let imageSizeCapability: ImageSizeCapability?
    /// Test seam for row sizes; production reads `SectionItemLimitSupport.shared`.
    private let sectionItemLimitSupport: SectionItemLimitSupport?
    /// Per server (`RefreshAccountIdentity.serverId`), the title-page
    /// features it advertised (`box_sets`, `item_collections`), so title
    /// pages do not reread the search capabilities on every visit. Only a
    /// yes is kept: a server upgraded while the app runs shows its rows on
    /// the next title page.
    private var advertisedFeatures: [String: Set<KeyPath<CatalogSearchFeatures, Bool>>] = [:]
    private static let titlePageFeatures: [KeyPath<CatalogSearchFeatures, Bool>] = [\.boxSets, \.itemCollections]

    init(
        http: HTTPClient = .shared,
        tokenStore: TokenStore = .shared,
        ownerRecheckBarrier: (@Sendable () async -> Void)? = nil,
        imageSizeCapability: ImageSizeCapability? = nil,
        sectionItemLimitSupport: SectionItemLimitSupport? = nil
    ) {
        self.http = http
        self.tokenStore = tokenStore
        self.apiV2Client = APIv2Client(http: http, tokenStore: tokenStore)
        self.ownerRecheckBarrier = ownerRecheckBarrier
        self.imageSizeCapability = imageSizeCapability
        self.sectionItemLimitSupport = sectionItemLimitSupport
    }

    // MARK: - Session state accessors

    func currentServerUrl() async -> String {
        await tokenStore.getServerUrl()
    }

    func currentAccessToken() async -> String? {
        await tokenStore.getAccessToken()
    }

    /// The profile the session is acting as, or nil before one is selected.
    func currentProfileId() async -> String? {
        await tokenStore.getProfileId()
    }

    // MARK: - Image size selection

    /// Query entries asking the server for each artwork slot at the width
    /// `surface` draws it, which the server bakes into the image URLs it
    /// returns.
    ///
    /// One place decides this for every image-bearing endpoint; call sites
    /// pass it as the `APIv2Client` method's `artwork`. Empty while the
    /// server offers no sizing. A server without per-slot widths gets
    /// `image_size=large` from tvOS and nothing from iOS and macOS, except
    /// for `slotWidthsOnly` reads, which keep sending nothing there: reads
    /// that never sent a size, including the recommendation reads, which such
    /// a server rejects with `422` when given any size.
    func artworkQuery(_ surface: ArtworkSurface, slotWidthsOnly: Bool = false) async -> [String: String] {
        await (imageSizeCapability ?? .shared).requestQueryForImageRequest(surface, slotWidthsOnly: slotWidthsOnly)
    }

    /// `GET /api/v2/images/capabilities`. Throws `HTTPError.http(404, _)`
    /// on servers that predate image-size selection; the caller treats
    /// that as "feature off".
    func imageSizeCapability() async throws -> ImageSizeCapabilityResponse {
        try await http.get("/api/v2/images/capabilities")
    }

    // MARK: - Typed endpoint methods

    // --- Auth ---

    /// `GET /api/v2/account/me`. The v2 read also binds the verified account
    /// ID to a session installed without one (`APIv2Client.currentUser`).
    func currentUser() async throws -> UserInfo {
        let account = try await apiV2Client.currentUser()
        return UserInfo(
            id: account.id,
            username: account.username,
            isAdmin: account.role == .admin
        )
    }

    // --- Home / sections ---

    /// The acting profile's Home rows. The read carries the owner it was
    /// fetched for so a caller can refuse to apply it after a switch.
    func homeSections() async throws -> APIv2HomeSectionsRead {
        let auth = try await detailReadAuth()
        let artwork = await artworkQuery(.home)
        let read = try await withSectionItemLimit(auth) { itemLimit in
            try await apiV2Client.homeSections(artwork: artwork, itemLimit: itemLimit, auth: auth)
        }
        return APIv2HomeSectionsRead(auth: read.auth, response: SectionRowLimit.capped(read.response))
    }

    /// True while `auth` still names the active server, account and profile.
    func isCurrentOwner(_ auth: CapturedOrdinaryRequestAuth) async -> Bool {
        await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil
    }

    /// Hide an in-progress card until it is played again. The server keys
    /// the dismissal on the card's exact `progress_updated_at`.
    func dismissContinueWatchingItem(contentId: String, progressUpdatedAt: String) async throws {
        try await apiV2Client.dismissHomeItem(
            id: contentId, progressUpdatedAt: progressUpdatedAt, seriesId: nil,
            auth: await tokenStore.captureOrdinaryRequestAuth()
        )
    }

    /// Next Up episodes carry no progress row, so the server keys their
    /// dismissal on the parent series instead of `progress_updated_at`.
    func dismissNextUpItem(contentId: String, seriesId: String) async throws {
        try await apiV2Client.dismissHomeItem(
            id: contentId, progressUpdatedAt: nil, seriesId: seriesId,
            auth: await tokenStore.captureOrdinaryRequestAuth()
        )
    }

    /// The library's sections as the acting profile sees them. Like Home,
    /// the read carries the owner it was fetched for so a caller can refuse
    /// to cache or show it after a switch.
    func librarySections(libraryId: Int) async throws -> APIv2LibrarySectionsRead {
        let auth = try await detailReadAuth()
        let artwork = await artworkQuery(.shelves)
        let read = try await withSectionItemLimit(auth) { itemLimit in
            try await apiV2Client.librarySections(id: libraryId, artwork: artwork, itemLimit: itemLimit, auth: auth)
        }
        return APIv2LibrarySectionsRead(
            libraryId: read.libraryId, auth: read.auth, response: SectionRowLimit.capped(read.response)
        )
    }

    /// Runs a section read with the `item_limit` the server accepts. A server
    /// that refuses the parameter is remembered as not offering it and read
    /// again without it.
    private func withSectionItemLimit<Read>(
        _ auth: CapturedOrdinaryRequestAuth,
        _ read: (Int?) async throws -> Read
    ) async throws -> Read {
        let support = sectionItemLimitSupport ?? .shared
        let serverID = auth.account.serverId
        guard let itemLimit = support.itemLimit(serverID: serverID) else { return try await read(nil) }
        do {
            return try await read(itemLimit)
        } catch where SectionRowLimit.isUnsupportedItemLimit(error) {
            support.record(nil, serverID: serverID)
            return try await read(nil)
        }
    }

    /// The server's `section_item_limit_max`, nil when it offers none. A
    /// server without the Home capabilities read offers none.
    func homeSectionItemLimitMax() async throws -> (serverID: String, max: Int?) {
        let auth = try await detailReadAuth()
        do {
            let capabilities = try await apiV2Client.homeCapabilities(auth: auth)
            return (auth.account.serverId, capabilities.sectionItemLimitMax)
        } catch let error as APIv2Error where error.indicatesMissingEndpoint {
            return (auth.account.serverId, nil)
        }
    }

    /// Cards the recommendation engine considers similar to `contentId`,
    /// in ranked order. Owner-scoped; see ``requireCurrentOwner(_:)``.
    func recommendationsSimilar(contentId: String, limit: Int = 12) async throws -> [BrowseItem] {
        let auth = try await detailReadAuth()
        let cards = try await apiV2Client.similarCards(
            id: contentId, limit: limit, artwork: await artworkQuery(.similar, slotWidthsOnly: true), auth: auth
        )
        try await requireCurrentOwner(auth)
        return cards
    }

    func recommendationsDiscover() async throws -> SectionsResponse {
        let auth = try await detailReadAuth()
        let rows = try await apiV2Client.discover(artwork: await artworkQuery(.shelves, slotWidthsOnly: true), auth: auth)
        let resolved = rows.enumerated().map { index, row -> ResolvedSection in
            ResolvedSection(
                id: "discover_\(index)_\(row.type)",
                sectionType: row.type,
                title: row.title,
                featured: false,
                itemLimit: row.items.count,
                totalCount: row.items.count,
                isCustom: false,
                customized: false,
                items: row.items,
                titleKey: row.titleKey,
                titleArgs: row.titleArgs
            )
        }
        let response = SectionsResponse(sections: resolved)
        try await requireCurrentOwner(auth)
        return response
    }

    // --- Calendar ---

    /// Upcoming releases/airings grouped by viewer-local day. `start` /
    /// `end` are inclusive "YYYY-MM-DD" bounds (the server caps the
    /// window at 31 days); `timezone` is the viewer's IANA identifier
    /// used for day grouping.
    func calendarEvents(
        start: String,
        end: String,
        filter: String,
        timezone: String
    ) async throws -> CalendarResponse {
        let auth = try await detailReadAuth()
        let response = try await apiV2Client.calendar(
            start: start, end: end, filter: filter, timezone: timezone, auth: auth
        )
        // The week is cached per profile; never hand one profile's week to the next.
        try await requireCurrentOwner(auth)
        return response
    }

    // --- Catalog ---

    /// Every catalog-shaped list (browse, search, history, person credits,
    /// collection items) pages through here. The first page captures the
    /// acting owner and the image size; `nextCatalogPage` reuses both from
    /// the continuation, so every page of one list matches the first. Large
    /// filter sets go through `POST /catalog/query` instead of a GET that
    /// the server would refuse.
    func catalogPage(_ query: APIv2CatalogQuery) async throws -> CatalogListPage {
        var query = query
        if query.artwork.isEmpty { query.artwork = await artworkQuery(.cards) }
        let auth = try await detailReadAuth()
        let page = CatalogListPage(try await apiV2Client.catalogPage(
            query: query, operation: query.preferredOperation, auth: auth
        ))
        try await requireCurrentOwner(auth)
        do {
            return try await leavingOutBooks(page, query: query)
        } catch where APIv2Error.isCatalogRestart(error) {
            guard let continuation = page.continuation else { throw error }
            return try await restartedCatalogPage(continuation)
        }
    }

    /// The page with what the list has left out so far. The apps leave out
    /// books that are only ebooks, so a page can hold a few titles or none. A
    /// grid asks for the next page when one of its last cards appears, so too
    /// few new ones would end the list; this reads on until there are enough
    /// for that, or the list ends. The client refuses a cursor the list
    /// already used, so a list that goes in circles ends with an error.
    private func leavingOutBooks(
        _ first: CatalogListPage, query: APIv2CatalogQuery, alreadyLeftOut: Bool = false
    ) async throws -> CatalogListPage {
        var page = first
        let leftOutHere = first.response.leavesOutBooks
        // A probe asks for fewer titles than a grid needs.
        let enough = min(catalogGridLoadMoreLead, query.limit)
        while leftOutHere, page.response.items.count < enough, query.seek == nil, let next = page.continuation {
            let shown = page.response.items
            page = CatalogListPage(try await apiV2Client.nextCatalogPage(next), startsOver: first.startsOver)
            try await requireCurrentOwner(next.auth)
            page.response.prepend(shown)
        }
        if alreadyLeftOut || leftOutHere {
            // A page that has some has already dropped its total, or has
            // the whole list and counted it.
            if !page.response.leavesOutBooks { page.response.leaveOutBooks() }
            page.continuation?.leavesOutBooks = true
        } else if page.continuation != nil, query.mixesTypes, await mayHoldEbooks(query) {
            // A later page can still have some.
            page.response.dropTotal()
        }
        return page
    }

    /// Also when the libraries are not known yet.
    private func mayHoldEbooks(_ query: APIv2CatalogQuery) async -> Bool {
        await MainActor.run {
            let known: LibrariesResponse? = ResponseCache.shared.get(CacheKey.userLibraries)
            return known?.mayHoldEbooks(inLibrary: query.libraryId) ?? true
        }
    }

    /// The page after `continuation`, read for the owner and query of the
    /// first page. A changed owner throws instead of returning their cards.
    /// When the server rejects the cursor because the list changed, this
    /// reads a fresh first page for the same owner and query instead, marked
    /// `startsOver`, so the caller never resends a dead cursor.
    func nextCatalogPage(_ continuation: APIv2CatalogContinuation) async throws -> CatalogListPage {
        do {
            let page = CatalogListPage(try await apiV2Client.nextCatalogPage(continuation))
            try await requireCurrentOwner(continuation.auth)
            return try await leavingOutBooks(page, query: continuation.query, alreadyLeftOut: continuation.leavesOutBooks)
        } catch where APIv2Error.isCatalogRestart(error) {
            return try await restartedCatalogPage(continuation)
        }
    }

    /// A single restart covers the whole read, including pages skipped for
    /// ebooks. Discard partial results and let a second rejection propagate.
    private func restartedCatalogPage(_ continuation: APIv2CatalogContinuation) async throws -> CatalogListPage {
        let page = CatalogListPage(try await apiV2Client.catalogPage(
            query: continuation.query, operation: continuation.operation, auth: continuation.auth
        ), startsOver: true)
        try await requireCurrentOwner(continuation.auth)
        return try await leavingOutBooks(page, query: continuation.query)
    }

    /// The letter index of the title-ordered list `query` pages, or nil from
    /// a server that has none (it answers the route with 404, or 501 when its
    /// store cannot count by letter).
    func catalogLetters(_ query: APIv2CatalogQuery) async throws -> APIv2CatalogLetters? {
        let auth = try await detailReadAuth()
        let letters: APIv2CatalogLetters
        do {
            letters = try await apiV2Client.catalogLetters(APIv2CatalogLettersQuery(query), auth: auth)
        } catch let error as APIv2Error {
            switch error {
            case .serverUpdateRequired, .httpStatus(404), .httpStatus(405), .httpStatus(501): return nil
            case .problem(let problem) where [404, 405, 501].contains(problem.status): return nil
            default: throw error
            }
        }
        try await requireCurrentOwner(auth)
        return letters
    }

    func itemDetail(
        contentId: String,
        libraryId: Int? = nil,
        owner: CapturedOrdinaryRequestAuth? = nil
    ) async throws -> ItemDetail {
        let auth: CapturedOrdinaryRequestAuth
        if let owner {
            guard await isCurrentOwner(owner) else { throw HTTPError.requestIdentityChanged }
            auth = owner
        } else {
            auth = try await detailReadAuth()
        }
        let item = try await apiV2Client.catalogItem(
            id: contentId, libraryId: libraryId.map(String.init),
            artwork: await artworkQuery(.detail), auth: auth
        )
        let detail = try ItemDetail(catalog: item)
        try await requireCurrentOwner(auth)
        return detail
    }

    /// Synchronous snapshot of the active credential owner on this API client's token store.
    nonisolated var ownerSnapshot: CredentialOwnerSnapshot {
        tokenStore.ownerSnapshot
    }

    /// Synchronous snapshot of the active temporary handoff owner on this API client's token store, if any.
    nonisolated var temporaryOwnerSnapshot: CredentialOwnerSnapshot? {
        tokenStore.temporaryOwnerSnapshot
    }

    /// Captures the current request auth snapshot from this API client's token store.
    func captureOrdinaryRequestAuth() async -> CapturedOrdinaryRequestAuth? {
        await tokenStore.captureOrdinaryRequestAuth()
    }

    /// The owner a write is sent for. Without one nothing is sent, which the
    /// error says, so the write reads as a definite failure.
    func captureMutationAuth() async throws -> CapturedOrdinaryRequestAuth {
        try await mutationAuth()
    }

    private func mutationAuth(_ supplied: CapturedOrdinaryRequestAuth? = nil) async throws -> CapturedOrdinaryRequestAuth {
        if let supplied { return supplied }
        guard let auth = await tokenStore.captureOrdinaryRequestAuth() else {
            throw APIv2OwnerChangedBeforeDispatch()
        }
        return auth
    }

    private func detailReadAuth() async throws -> CapturedOrdinaryRequestAuth {
        guard let auth = await tokenStore.captureOrdinaryRequestAuth() else {
            throw HTTPError.requestIdentityChanged
        }
        return auth
    }

    /// Refuses a read's result once its owner is no longer the acting one.
    /// The client's owner fence covers the round trip; this covers decoding,
    /// projection and the hop back to this actor.
    private func requireCurrentOwner(_ auth: CapturedOrdinaryRequestAuth) async throws {
        await ownerRecheckBarrier?()
        guard await isCurrentOwner(auth) else { throw HTTPError.requestIdentityChanged }
    }

    /// Facet vocabulary for one library (or all of them). Without
    /// `includeTechnical` the server skips the file-derived resolution /
    /// audio / subtitle facets. Facets follow the profile's library access,
    /// so the read is refused if the owner changed while it was in flight.
    func catalogFilters(
        libraryId: Int?, source: String? = nil, includeTechnical: Bool = true
    ) async throws -> APIv2CatalogFilters {
        let auth = try await detailReadAuth()
        let filters = try await apiV2Client.catalogFilters(
            libraryId: libraryId.map(String.init), source: source, includeTechnical: includeTechnical, auth: auth
        )
        try await requireCurrentOwner(auth)
        return filters
    }

    /// The series' seasons. Apple TV's season row shows labels only, so
    /// there the posters are read only with `posters`: for the series
    /// detail, whose missing and upcoming cards fall back to them. Other
    /// platforms always read them.
    func seasons(seriesId: String, libraryId: Int? = nil, posters: Bool = false) async throws -> SeasonsResponse {
        let auth = try await detailReadAuth()
        #if os(tvOS)
        let includeArtwork: Bool? = posters ? nil : false
        #else
        let includeArtwork: Bool? = nil
        #endif
        let seasons = try await apiV2Client.catalogSeasons(
            seriesId: seriesId, libraryId: libraryId.map(String.init),
            artwork: await artworkQuery(posters ? .seriesSeasons : .seasons), includeArtwork: includeArtwork,
            auth: auth
        )
        let response = SeasonsResponse(seasons: try seasons.map { try Season(catalog: $0) })
        try await requireCurrentOwner(auth)
        return response
    }

    /// Whether the server lists a season's fileless episodes, and a
    /// series' fileless seasons.
    func unavailableEpisodesSupport() async throws -> UnavailableEpisodesSupport {
        try await apiV2Client.unavailableEpisodesSupport()
    }

    /// The series' fileless seasons, missing or upcoming as of `today`.
    func unavailableSeasons(seriesId: String, libraryId: Int? = nil, today: String) async throws -> [UnavailableSeason] {
        try await apiV2Client.catalogUnavailableSeasons(
            seriesId: seriesId, libraryId: libraryId.map(String.init), today: today,
            artwork: await artworkQuery(.seasons))
    }

    /// The season's fileless episodes, upcoming and missing.
    func unavailableEpisodes(seasonId: String, libraryId: Int? = nil) async throws -> [EpisodeListItem] {
        let episodes = try await apiV2Client.catalogUnavailableEpisodes(
            seasonId: seasonId, libraryId: libraryId.map(String.init), artwork: await artworkQuery(.episodes))
        return try episodes.map { try EpisodeListItem(catalog: $0) }
    }

    /// What the season's missing cards offer to request.
    func seasonRequestState(seasonId: String, libraryId: Int? = nil) async throws -> EpisodeGapSeasonRead {
        try await apiV2Client.catalogRequestState(seasonId: seasonId, libraryId: libraryId.map(String.init))
    }

    func episodes(seriesId: String, seasonNumber: Int, libraryId: Int? = nil) async throws -> EpisodesResponse {
        let auth = try await detailReadAuth()
        let episodes = try await apiV2Client.catalogEpisodes(
            seriesId: seriesId, seasonNumber: seasonNumber, libraryId: libraryId.map(String.init),
            artwork: await artworkQuery(.episodes), auth: auth
        )
        let response = EpisodesResponse(episodes: try episodes.map { try EpisodeListItem(catalog: $0) })
        try await requireCurrentOwner(auth)
        return response
    }

    /// The watch detail with this owner's track picks for its series (or
    /// movie) applied. A pick or "Auto" the viewer just made may still be on
    /// its way to the server: the read waits briefly for it and reads again
    /// once it is stored, and a pick that is still unsaved after the wait, or
    /// recently failed, is folded in rather than lost. Detail selectors and
    /// every playback start, including Next Up, read through here.
    func watchDetail(contentId: String, libraryId: Int? = nil) async throws -> WatchDetail {
        let auth = try await detailReadAuth()
        let artwork = await artworkQuery(.watch)
        let read = { [apiV2Client] in
            try await apiV2Client.watchDetail(
                id: contentId, libraryId: libraryId.map(String.init), artwork: artwork, auth: auth
            )
        }
        let detail = try await TrackSelectionPersistence.settledRead(owner: auth, read: read)
        try await requireCurrentOwner(auth)
        return detail
    }

    /// The seek-bar previews of `fileId`, one of `contentId`'s versions.
    func watchTrickplay(contentId: String, fileId: Int) async throws -> ServerTrickplay {
        let auth = try await detailReadAuth()
        let manifest = try ServerTrickplay(v2: try await apiV2Client.watchTrickplay(id: contentId, fileId: fileId, auth: auth))
        try await requireCurrentOwner(auth)
        return manifest
    }

    func person(id: String) async throws -> Person {
        let auth = try await detailReadAuth()
        let person = try Person(catalog: try await apiV2Client.catalogPerson(id: id, auth: auth))
        try await requireCurrentOwner(auth)
        return person
    }

    /// The search features this server offers; see ``CatalogSearchFeatures``.
    /// A server without the capabilities read (v1-only, or answering 404)
    /// offers none. Any other failure throws: a server that timed out or
    /// refused the credentials has not said what it supports.
    func catalogSearchFeatures() async throws -> CatalogSearchFeatures {
        try await catalogSearchFeatures(auth: detailReadAuth())
    }

    private func catalogSearchFeatures(auth: CapturedOrdinaryRequestAuth) async throws -> CatalogSearchFeatures {
        do {
            return CatalogSearchFeatures(try await apiV2Client.catalogSearchCapabilities(auth: auth))
        } catch let error as APIv2Error where error.indicatesMissingEndpoint {
            return CatalogSearchFeatures()
        }
    }

    /// People matching `query` for the acting profile, exact names first.
    func searchPeople(query: String, mediaScope: String?, limit: Int) async throws -> [Person] {
        let auth = try await detailReadAuth()
        let people = try await apiV2Client.searchPeople(query: query, limit: limit, mediaScope: mediaScope, auth: auth)
        guard await isCurrentOwner(auth) else { throw HTTPError.requestIdentityChanged }
        return try people.map { try Person(catalog: $0) }
    }

    /// A movie box set with its movies in `libraryId`, in release order.
    func boxSet(id: String, libraryId: Int) async throws -> CatalogBoxSetDetail {
        let auth = try await detailReadAuth()
        let detail = try await apiV2Client.catalogBoxSet(
            id: id, libraryId: String(libraryId),
            artwork: await artworkQuery(.detail), auth: auth
        )
        try await requireCurrentOwner(auth)
        return detail
    }

    /// The box set the movie `contentId` belongs to for the acting profile,
    /// opened from `libraryId` when known. Nil when it is in none the viewer
    /// sees, and without a request when the server does not advertise
    /// `box_sets`.
    func itemBoxSet(contentId: String, libraryId: Int?) async throws -> CatalogBoxSetDetail? {
        let auth = try await detailReadAuth()
        guard try await serverAdvertises(\.boxSets, auth: auth) else { return nil }
        let detail: CatalogBoxSetDetail?
        do {
            detail = try await apiV2Client.catalogItemBoxSet(
                id: contentId, libraryId: libraryId.map(String.init),
                artwork: await artworkQuery(.detail), auth: auth
            )
        } catch let error as APIv2Error where error.indicatesMissingEndpoint {
            detail = nil
        }
        try await requireCurrentOwner(auth)
        return detail
    }

    /// A title-page search capability of `auth`'s server, read with that
    /// same auth so a server switch mid-read cannot file one server's answer
    /// under another. Every feature the read says yes to is kept, so a later
    /// check for the other feature on that server needs no read.
    private func serverAdvertises(
        _ feature: KeyPath<CatalogSearchFeatures, Bool>,
        auth: CapturedOrdinaryRequestAuth
    ) async throws -> Bool {
        let serverId = auth.account.serverId
        if advertisedFeatures[serverId]?.contains(feature) == true { return true }
        let features = try await catalogSearchFeatures(auth: auth)
        try await requireCurrentOwner(auth)
        advertisedFeatures[serverId, default: []].formUnion(Self.titlePageFeatures.filter { features[keyPath: $0] })
        return features[keyPath: feature]
    }

    /// The collections holding the movie or series `contentId` for the
    /// acting profile, opened from `libraryId` when known. Nil when the
    /// server has no such title for the viewer, and without a request when
    /// it does not advertise `item_collections`.
    func itemCollections(contentId: String, libraryId: Int?) async throws -> CatalogItemCollections? {
        let auth = try await detailReadAuth()
        guard try await serverAdvertises(\.itemCollections, auth: auth) else { return nil }
        let read: CatalogItemCollections?
        do {
            read = try await apiV2Client.catalogItemCollections(
                id: contentId, libraryId: libraryId.map(String.init),
                artwork: await artworkQuery(.detail), auth: auth
            )
        } catch let error as APIv2Error {
            switch error {
            case .httpStatus(404): read = nil
            case .problem(let problem) where problem.status == 404: read = nil
            default: throw error
            }
        }
        try await requireCurrentOwner(auth)
        return read
    }

    /// Box sets matching `query` for the acting profile, best match first.
    func searchBoxSets(query: String, limit: Int) async throws -> [CatalogBoxSet] {
        let auth = try await detailReadAuth()
        let boxSets = try await apiV2Client.searchCatalogBoxSets(query: query, limit: limit, auth: auth)
        guard await isCurrentOwner(auth) else { throw HTTPError.requestIdentityChanged }
        return boxSets
    }

    /// Queue a provider refresh of the person. `non_retryable`: one dispatch,
    /// never replayed; see ``APIv2Client/refreshPerson(id:auth:)``.
    func refreshPerson(id: String) async throws {
        try await apiV2Client.refreshPerson(id: id, auth: try await detailReadAuth())
    }

    /// Ask the server to look for trailers for a movie or series.
    ///
    /// Three expected outcomes, all decoded from a body: `202` +
    /// `{"status":"queued"}` when a refresh started, `200` +
    /// `{"status":"cooldown","next_allowed_at":…}` when the item was checked
    /// too recently, and `200` + `{"status":"disabled"}` when remote videos
    /// are switched off for every library holding the item. Problems (`409`,
    /// `429` rate limit, …) and transport failures throw.
    ///
    /// The route is `non_retryable`: it is dispatched once, never replayed
    /// after a token refresh, and a lost answer is reported rather than retried.
    ///
    /// There is no job id: observe completion by re-fetching item detail
    /// until `videos` / `extras` change — see ``TrailerFetchCoordinator``.
    func requestTrailersRefresh(contentId: String) async throws -> TrailerRefreshResponse {
        try await apiV2Client.refreshTrailers(id: contentId, auth: try await detailReadAuth())
    }

    // --- Libraries ---

    /// `GET /api/v2/user/libraries`. The rows keep their numeric app IDs; a
    /// row whose ID is not a canonical positive integer fails the whole read
    /// rather than disappearing from the list.
    func libraries(requestIdentity: HTTPRequestIdentity? = nil) async throws -> LibrariesResponse {
        let rows = try await apiV2Client.userLibraries(expectedIdentity: requestIdentity)
        return LibrariesResponse(libraries: try rows.map(Library.init(v2:)))
    }

    /// The library's Collections tab. Personal collections in it belong to
    /// the acting profile, so a tab read for one profile is never returned
    /// once the session acts as another.
    func libraryCollections(libraryId: Int) async throws -> LibraryCollectionsResponse {
        let auth = try await detailReadAuth()
        let tab = try await apiV2Client.libraryCollectionTab(libraryId: String(libraryId), auth: auth)
        let response = LibraryCollectionsResponse(tab)
        try await requireCurrentOwner(auth)
        return response
    }

    // --- Personal data ---

    /// Whether the server lists Not interested titles. Throws on a server
    /// that predates the feature, as on any failed read.
    func offersNotInterested() async throws -> Bool {
        let auth = try await detailReadAuth()
        let offered = try await apiV2Client.offersNotInterested(auth: auth)
        try await requireCurrentOwner(auth)
        return offered
    }

    /// The acting profile's whole favorites, watchlist or Not interested
    /// list, read page by page. The screens filter it locally by media type.
    func personalList(_ kind: APIv2PersonalListKind) async throws -> CatalogResponse {
        let auth = try await detailReadAuth()
        let list = try await apiV2Client.personalListItems(
            kind: kind, artwork: await artworkQuery(.lists), auth: auth
        )
        try await requireCurrentOwner(auth)
        return list
    }

    // --- Collections (personal) ---

    /// The acting profile's collections and the account's groups. A list read
    /// for one profile is never returned once the session acts as another.
    func collections(containsItem: String? = nil) async throws -> CollectionsResponse {
        let auth = try await detailReadAuth()
        let list = try await apiV2Client.personalCollections(containsItem: containsItem, auth: auth)
        let response = CollectionsResponse(collections: list.items, groups: list.groups)
        try await requireCurrentOwner(auth)
        return response
    }

    /// Whether the acting account's store supports collection groups, sharing, and `contains_item`.
    func collectionCapabilities() async throws -> APIv2CollectionCapabilities {
        let auth = try await detailReadAuth()
        let capabilities = try await apiV2Client.collectionCapabilities(auth: auth)
        try await requireCurrentOwner(auth)
        return capabilities
    }

    /// Reads collection capabilities, returning `nil` only when the server does
    /// not expose the capabilities route (v1-only or 404). Any other failure throws.
    func collectionCapabilitiesIfSupported() async throws -> APIv2CollectionCapabilities? {
        do {
            return try await collectionCapabilities()
        } catch let error as APIv2Error where error.indicatesMissingEndpoint {
            return nil
        }
    }

    /// `non_retryable`: dispatched once. A lost answer may still have created
    /// the collection, so the caller re-reads the list instead of resending.
    func createCollection(
        name: String,
        auth: CapturedOrdinaryRequestAuth? = nil
    ) async throws -> UserCollection {
        return try await apiV2Client.createCollection(name: name, auth: try await mutationAuth(auth))
    }

    /// The canonical collection and the version an edit of it must send.
    func collectionEditor(id: String) async throws -> CollectionEditor<UserCollection> {
        let auth = try await detailReadAuth()
        let editor = try await apiV2Client.collectionEditor(id: id, auth: auth)
        try await requireCurrentOwner(auth)
        return editor
    }

    func deleteCollection(_ version: CollectionEditVersion) async throws {
        try await apiV2Client.deleteCollection(version)
    }

    /// Move a personal collection between groups (pass `nil` for
    /// Ungrouped). Returns the updated collection.
    func moveCollection(_ version: CollectionEditVersion, toGroupId groupId: String?) async throws -> UserCollection {
        try await apiV2Client.moveCollection(version, toGroupId: groupId)
    }

    func addItemToCollection(
        collectionId: String,
        itemId: String,
        position: Int = 0,
        auth: CapturedOrdinaryRequestAuth? = nil
    ) async throws {
        try await apiV2Client.addItemToCollection(
            collectionId: collectionId,
            itemId: itemId,
            position: position,
            auth: try await mutationAuth(auth)
        )
    }

    func removeItemFromCollection(
        collectionId: String,
        itemId: String,
        auth: CapturedOrdinaryRequestAuth? = nil
    ) async throws {
        try await apiV2Client.removeItemFromCollection(
            collectionId: collectionId,
            itemId: itemId,
            auth: try await mutationAuth(auth)
        )
    }

    func setCollectionShared(_ version: CollectionEditVersion, isShared: Bool) async throws -> UserCollection {
        try await apiV2Client.setCollectionShared(version, isShared: isShared)
    }

    func catalogItemCollectionIds(itemId: String) async throws -> Set<String> {
        let auth = try await detailReadAuth()
        let ids = try await apiV2Client.catalogItemCollectionIds(itemId: itemId, auth: auth)
        try await requireCurrentOwner(auth)
        return ids
    }

    // --- Profile Sections Layout ---

    /// The page's rows with their configs, without the profile's saved overrides.
    func profileSectionSettings(
        scope: ProfileSectionsScope,
        auth: CapturedOrdinaryRequestAuth
    ) async throws -> [APIv2ProfileSectionSetting] {
        let rows = try await apiV2Client.profileSectionSettings(scope: scope, auth: auth)
        try await requireCurrentOwner(auth)
        return rows
    }

    func profileLayout(scope: ProfileSectionsScope = .home) async throws -> APIv2ProfileLayoutRead {
        let auth = try await detailReadAuth()
        async let rows = apiV2Client.profileSectionSettings(scope: scope, auth: auth)
        async let saved = apiV2Client.profileSectionOverrides(scope: scope, auth: auth)
        let (resolvedRows, resolvedSaved) = try await (rows, saved)
        try await requireCurrentOwner(auth)
        return APIv2ProfileLayoutRead(auth: auth, scope: scope, rows: resolvedRows, saved: resolvedSaved)
    }

    func saveProfileLayout(
        _ overrides: [APIv2SectionOverride],
        scope: ProfileSectionsScope = .home,
        auth: CapturedOrdinaryRequestAuth
    ) async throws {
        try await apiV2Client.replaceProfileSectionOverrides(overrides, scope: scope, auth: auth)
    }

    func resetProfileLayout(
        scope: ProfileSectionsScope = .home,
        auth: CapturedOrdinaryRequestAuth
    ) async throws {
        try await apiV2Client.resetProfileSectionOverrides(scope: scope, auth: auth)
    }

    func sectionRecipeCatalog() async throws -> APIv2RecipeCatalog {
        let auth = try await detailReadAuth()
        let catalog = try await apiV2Client.sectionRecipeCatalog(auth: auth)
        try await requireCurrentOwner(auth)
        return catalog
    }

    // --- Theme music ---

    func themeSongsCapability() async throws -> APIv2ThemeSongsCapability {
        let auth = try await detailReadAuth()
        let capability = try await apiV2Client.themeSongsCapability(auth: auth)
        try await requireCurrentOwner(auth)
        return capability
    }

    /// A fresh grant for one theme, listing what AVFoundation decodes so the
    /// server converts the rest. A relative URL is this server's own audio
    /// route; an absolute one is a proxy's origin and is used as given.
    func themePlayback(ownerId: String, themeId: String) async throws -> ThemeMusicGrant {
        let auth = try await detailReadAuth()
        let formats = AppleDecodeCapabilities.themeAudioFormats.map {
            APIv2ThemeAudioFormat(container: $0.container, audioCodec: $0.codec)
        }
        let wire = try await apiV2Client.themePlayback(ownerId: ownerId, themeId: themeId, accepting: formats, auth: auth)
        try await requireCurrentOwner(auth)
        guard let url = Self.themeAudioURL(wire.url, serverURL: await currentServerUrl()) else {
            throw APIv2Error.unsupportedCatalogReadValue
        }
        return ThemeMusicGrant(url: url, isConverted: wire.delivery == "converted")
    }

    static func themeAudioURL(_ raw: String, serverURL: String) -> URL? {
        if raw.hasPrefix("/") {
            var base = serverURL
            while base.hasSuffix("/") { base.removeLast() }
            return URL(string: base + raw)
        }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil else { return nil }
        return url
    }

    // --- Shuffle ---

    func shuffleCapability() async throws -> APIv2ShuffleCapability {
        try await apiV2Client.shuffleCapability(auth: try await detailReadAuth())
    }

    // --- Ratings ---

    func shownRatingSources() async throws -> Set<String> {
        try await apiV2Client.shownRatingSources(auth: try await detailReadAuth())
    }

    /// `non_retryable`: dispatched once. A lost answer leaves an unused
    /// shuffle that the server deletes with other abandoned ones.
    ///
    /// Shuffle answers are owner-scoped like other reads; see
    /// ``requireCurrentOwner(_:)``. One that arrives after a server or
    /// profile switch is refused, so it never opens a player or replaces a
    /// pick for the new owner.
    func createShuffle(scope: ShuffleScopeRequest) async throws -> APIv2Shuffle {
        let auth = try await mutationAuth()
        let shuffle = try await apiV2Client.createShuffle(
            scope: scope, artwork: await artworkQuery(.shuffle), auth: auth
        )
        try await requireCurrentOwner(auth)
        return shuffle
    }

    func shuffle(id: String) async throws -> APIv2Shuffle {
        let auth = try await detailReadAuth()
        let shuffle = try await apiV2Client.shuffle(id: id, artwork: await artworkQuery(.shuffle), auth: auth)
        try await requireCurrentOwner(auth)
        return shuffle
    }

    func advanceShuffle(id: String, fromContentId: String) async throws -> APIv2Shuffle {
        let auth = try await mutationAuth()
        let shuffle = try await apiV2Client.advanceShuffle(
            id: id, fromContentId: fromContentId,
            artwork: await artworkQuery(.shuffle), auth: auth
        )
        try await requireCurrentOwner(auth)
        return shuffle
    }

    func skipShuffleItem(id: String, nextContentId: String) async throws -> APIv2Shuffle {
        let auth = try await mutationAuth()
        let shuffle = try await apiV2Client.skipShuffleItem(
            id: id, nextContentId: nextContentId,
            artwork: await artworkQuery(.shuffle), auth: auth
        )
        try await requireCurrentOwner(auth)
        return shuffle
    }

    func deleteShuffle(id: String) async throws {
        try await apiV2Client.deleteShuffle(id: id, auth: try await mutationAuth())
    }

    // --- Collection groups (personal) ---

    /// `non_retryable`, like ``createCollection(name:)``.
    func createCollectionGroup(name: String) async throws -> CollectionGroup {
        try await apiV2Client.createCollectionGroup(name: name, auth: try await mutationAuth())
    }

    func collectionGroupEditor(id: String) async throws -> CollectionEditor<CollectionGroup> {
        let auth = try await detailReadAuth()
        let editor = try await apiV2Client.collectionGroupEditor(id: id, auth: auth)
        try await requireCurrentOwner(auth)
        return editor
    }

    func renameCollectionGroup(_ version: CollectionEditVersion, name: String) async throws -> CollectionGroup {
        try await apiV2Client.renameCollectionGroup(version, name: name)
    }

    func deleteCollectionGroup(_ version: CollectionEditVersion) async throws {
        try await apiV2Client.deleteCollectionGroup(version)
    }

    // --- Profiles ---

    func profileAvatarCatalog(locale: String) async -> [ProfileAvatarCatalog.Category] {
        guard let catalog = try? await apiV2Client.profileAvatarCatalog(locale: locale), catalog.isValid else {
            return ProfileAvatarCatalog.legacyCategories
        }
        return catalog.categories
    }

    func listProfiles() async throws -> [UserProfile] {
        try await apiV2Client.householdProfiles()
    }

    /// The profile list with the optional members this server accepts; the
    /// new-profile form reads `requestsAllowedSupported` from it.
    func householdProfileList() async throws -> HouseholdProfileList {
        try await apiV2Client.householdProfileList()
    }

    /// Verifies a protected profile without mutating process-wide identity.
    /// `AuthService` uses this to finish the network round trip first, then
    /// commit profile ID and proof together behind HTTPClient's transition
    /// barrier.
    func verifyProfileSelection(profileId: String, pin: String?) async throws -> String? {
        // No PIN: nothing to verify, and `/verify-pin` rejects an empty PIN
        // with 422.
        if let pin, !pin.isEmpty {
            // A wrong PIN is a 200 with `valid: false`, not an error status.
            let response = try await apiV2Client.verifyHouseholdPIN(id: profileId, pin: pin)
            guard response.valid else {
                throw ProfileTransitionError.incorrectPIN
            }
            return response.profileToken
        }
        return nil
    }

    /// `POST /api/v2/profiles` is `non_retryable`: it is sent once, and a
    /// failure is never replayed here. `CreateProfileFailure` decides what the
    /// form tells the user.
    func createProfile(
        name: String,
        avatarEmoji: String?,
        pin: String?,
        isChild: Bool,
        maxContentRating: String? = nil,
        libraryRestrictionsEnabled: Bool = false,
        allowedLibraryIds: [Int] = [],
        requestsAllowed: Bool? = nil
    ) async throws -> UserProfile {
        try await apiV2Client.createHouseholdProfile(
            CreateProfileRequestBody(
                name: name,
                avatar: avatarEmoji,
                pin: pin,
                isChild: isChild,
                maxContentRating: maxContentRating,
                libraryRestrictionsEnabled: libraryRestrictionsEnabled,
                allowedLibraryIds: allowedLibraryIds,
                requestsAllowed: requestsAllowed
            )
        )
    }

    /// Patch the active profile through `PATCH /api/v2/profiles/{id}`. Only
    /// the set fields are sent; the server leaves the rest untouched. Used by
    /// the onboarding tour's profile-field steps. The write is
    /// `non_retryable` and is sent once.
    func updateProfile(profileId: String, body: UpdateProfileBody) async throws {
        _ = try await apiV2Client.updateProfile(id: profileId, patch: body.asAPIv2Patch)
    }
}

// MARK: - Supporting Types

enum APIError: LocalizedError {
    case httpError(statusCode: Int)
    case unsupportedMedia(String)

    var errorDescription: String? {
        switch self {
        case .httpError(let code):
            return AppLanguage.string(.errorsAppleHttpStatus("\(code)"))
        case .unsupportedMedia(let message):
            return message
        }
    }
}

extension APIv2Error {
    /// A legacy server or an absent optional route, never a transient failure.
    var indicatesMissingEndpoint: Bool {
        switch self {
        case .serverUpdateRequired, .httpStatus(404): true
        case .problem(let problem): problem.status == 404
        default: false
        }
    }
}
