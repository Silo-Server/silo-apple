import Foundation

extension Notification.Name {
    static let userLibrariesDidRefresh = Notification.Name("userLibrariesDidRefresh")
}

@MainActor
enum StartupContentPrefetcher {
    /// Home rows' artwork bytes warmed past what Home itself shows.
    private static let maxHomeArtworkURLs = 40
    private static let maxSectionArtworkURLs = 12
    /// For You shows two eight-card rows in its initial viewport. Logos are
    /// tiny compared with backdrops, so warm exactly those visible candidates
    /// rather than waiting for each focus rest to begin its own request.
    #if os(tvOS)
    private static let maxRecommendationLogoURLs = 16
    #endif
    private static let maxBrowseArtworkURLs = 12
    #if os(tvOS)
    /// About the first three rows of the library grid.
    private static let maxGridArtworkURLs = 18
    #endif
    private static let maxProfileArtworkURLs = 8
    private static let browsePageSize = 60

    private static let profiles = SharedFetch<[UserProfile]>()
    private static let homeSections = SharedFetch<APIv2HomeSectionsRead>()
    private static let recommendations = SharedFetch<SectionsResponse>()
    private static var recommendationsOwner: CredentialOwnerSnapshot?
    /// Most screens read the library list as they appear; reuse a result this
    /// fresh instead of repeating the request at launch.
    private static let userLibraries = SharedFetch<LibrariesResponse>(reuseWindow: .seconds(15))
    private static var librarySections: [Int: SharedFetch<APIv2LibrarySectionsRead>] = [:]
    private static var browseFirstPages: [String: SharedFetch<CatalogListPage>] = [:]
    #if os(tvOS)
    /// One bounded cold-start warmup for the Series library the top-level tab
    /// will actually open: its landing payload plus the first Series hero, so
    /// Select never paints a loading action pill before the detail screen.
    private static var tvSeriesLandingTasks: [Int: Task<Void, Never>] = [:]
    #endif
    private static var profileScopedGeneration = 0
    private static var homeSectionsGeneration = 0
    private static var librarySectionsGeneration: [Int: Int] = [:]
    private static var profilesGeneration = 0
    private static var librariesRevision: UInt64 = 0
    private static var librariesOwner: CredentialOwnerSnapshot?

    struct LibraryUpdate {
        let scope: AccountScope?
        let revision: UInt64
        let response: LibrariesResponse

        @MainActor
        var current: LibrariesResponse? {
            scope == AccountScope.current && revision == librariesRevision ? response : nil
        }
    }

    static func invalidateLibraries(keepSnapshot: Bool = false) {
        librariesRevision &+= 1
        userLibraries.reset()
        if !keepSnapshot { ResponseCache.shared.remove(CacheKey.userLibraries) }
    }

    static func invalidateProfiles() {
        profilesGeneration += 1
        profiles.reset()
        CurrentProfileStore.shared.invalidateRead()
        ProfilePrefsStore.shared.invalidateRead()
    }


    static func resetProfileScopedPrefetches() {
        profileScopedGeneration += 1
        librariesRevision &+= 1
        homeSections.reset()
        recommendations.reset()
        userLibraries.reset()
        librarySections.values.forEach { $0.reset() }
        librarySections.removeAll()
        librarySectionsGeneration.removeAll()
        browseFirstPages.values.forEach { $0.reset() }
        browseFirstPages.removeAll()
        #if os(tvOS)
        tvSeriesLandingTasks.values.forEach { $0.cancel() }
        tvSeriesLandingTasks.removeAll()
        #endif
    }

    static func resetAllPrefetches() {
        profilesGeneration += 1
        profiles.reset()
        resetProfileScopedPrefetches()
    }

    /// One return to the app owns this read. Only the foreground UI and
    /// diagnostics status refresh receive it. Consent and upload decisions
    /// always perform their own verification.
    @MainActor
    final class ForegroundProfiles {
        private let owner = TokenStore.shared.ownerSnapshot
        private let scope = AccountScope.current
        private let revision = profilesGeneration
        private let started = ContinuousClock.now
        private let task: Task<[UserProfile], Error>

        init(fetch: @escaping @MainActor () async throws -> [UserProfile] = { try await fetchProfiles() }) {
            task = Task { [scope, owner, revision] in
                try Self.validate(scope: scope, owner: owner, revision: revision)
                return try await fetch()
            }
        }

        func values() async throws -> [UserProfile] {
            let result = try await task.value
            try Self.validate(scope: scope, owner: owner, revision: revision)
            return result
        }

        private static func validate(scope: AccountScope?, owner: CredentialOwnerSnapshot, revision: Int) throws {
            try Task.checkCancellation()
            try validateProfilesGeneration(revision)
            guard scope == AccountScope.current, owner == TokenStore.shared.ownerSnapshot,
                  TokenStore.shared.temporaryOwnerSnapshot == nil else { throw CancellationError() }
        }

        /// A slow status exchange must recheck the profile independently.
        func verifiedChildFlag() async -> Bool? {
            guard let profiles = try? await values(), let id = scope?.profileId,
                  id == owner.profileId, id == AuthService.shared.profileId else { return nil }
            return Self.childFlag(in: profiles, profileID: id, elapsed: ContinuousClock.now - started)
        }

        static func childFlag(in profiles: [UserProfile], profileID: String, elapsed: Duration) -> Bool? {
            guard elapsed < .seconds(2) else { return nil }
            return profiles.first { $0.id == profileID }?.isChild
        }
    }

    static func prefetchProfiles() {
        Task {
            _ = try? await fetchProfiles()
        }
    }

    static func fetchProfiles() async throws -> [UserProfile] {
        let generation = profilesGeneration
        let prefetch = Prefetch("profiles", sharing: profiles) { try await AuthService.shared.getProfiles() }
        do {
            let result = try await prefetch.task.value
            try validateProfilesGeneration(generation)
            prefetch.finish()
            ResponseCache.shared.set(result, for: CacheKey.profiles)
            await AuthService.shared.reconcileAvailableProfiles(result)
            prefetchProfileArtwork(for: result)
            return result
        } catch {
            prefetch.finish(error: error)
            throw error
        }
    }

    /// Cancels only Home's current single-flight request and prevents any
    /// waiter on that generation from applying its stale response. The shared
    /// response cache is intentionally left intact for the caller to update.
    static func invalidateHomeSectionsInFlight() {
        homeSectionsGeneration += 1
        homeSections.reset()
    }

    /// Cancels a single library's in-flight sections request and bumps its
    /// generation so waiters on a pre-save flight never publish stale rows.
    static func invalidateLibrarySectionsInFlight(libraryId: Int) {
        librarySectionsGeneration[libraryId, default: 0] += 1
        librarySections[libraryId]?.reset()
    }

    /// Cancels every library's in-flight sections request and bumps its
    /// generation so pre-mutation library reads cannot repopulate the cache.
    static func invalidateAllLibrarySectionsInFlight() {
        for libraryId in librarySections.keys {
            invalidateLibrarySectionsInFlight(libraryId: libraryId)
        }
    }

    /// A personal-state change (watched, favorite, watchlist) alters these
    /// lists: requests already in flight carry the old rows, so callers that
    /// join after the change must start a fresh one.
    static func invalidateDerivedListsInFlight() {
        invalidateHomeSectionsInFlight()
        recommendations.reset()
        invalidateAllLibrarySectionsInFlight()
        browseFirstPages.values.forEach { $0.reset() }
    }

    /// Capture the active profile/server generation when a player is created.
    /// Call only AFTER its progress write completes. A late previous-profile
    /// player must never invalidate or refresh the new profile's Home cache.
    static func homeRefreshAfterPlaybackWrite() -> @MainActor () -> Void {
        let generation = profileScopedGeneration
        return {
            guard generation == profileScopedGeneration else { return }
            // Progress and watched state show on every derived list, not
            // only Home: drop them all and refresh a mounted Home.
            PersonalStateSync.invalidateDerivedLists()
        }
    }

    static func fetchHomeSections() async throws -> SectionsResponse {
        let profileGeneration = profileScopedGeneration
        while true {
            try Task.checkCancellation()
            let homeGeneration = homeSectionsGeneration
            do {
                return try await fetchHomeSections(profileGeneration: profileGeneration, homeGeneration: homeGeneration)
            } catch where profileScopedGeneration == profileGeneration && homeSectionsGeneration != homeGeneration {
                // Another Home window superseded the shared read. Join its
                // current generation so this window also receives fresh rows.
            }
        }
    }

    private static func fetchHomeSections(profileGeneration: Int, homeGeneration: Int) async throws -> SectionsResponse {
        let requestProfileID = AuthService.shared.profileId
        let prefetch = Prefetch("home_sections", sharing: homeSections) { try await SiloAPI.shared.homeSections() }
        do {
            let read = try await prefetch.task.value
            // The rows belong to the profile they were fetched for. Never
            // cache or show them once the session acts as someone else.
            let isCurrentOwner = await SiloAPI.shared.isCurrentOwner(read.auth)
            try validateProfileScopedGeneration(profileGeneration)
            try validateHomeSectionsGeneration(homeGeneration)
            guard isCurrentOwner else { throw HTTPError.requestIdentityChanged }
            prefetch.finish()
            ResponseCache.shared.set(read.response, for: CacheKey.homeSections, fetchedAt: prefetch.writeToken)
            prefetchHomeArtwork(for: read.response)
            return read.response
        } catch {
            // Emitted before the recovery call: `recoverFromInvalidProfile`
            // tears the session down to profile selection, and the breadcrumb
            // explaining why must precede the transition it causes.
            prefetch.finish(error: error)
            try validateProfileScopedGeneration(profileGeneration)
            try validateHomeSectionsGeneration(homeGeneration)
            if let requestProfileID,
               Self.indicatesInvalidProfile(error) {
                await AuthService.shared.recoverFromInvalidProfile(
                    expectedProfileID: requestProfileID
                )
            } else if requestProfileID != nil, Self.indicatesNotFound(error) {
                // A deleted profile is a plain `not_found` too. The account's
                // profile list tells them apart, and `fetchProfiles`
                // reconciles the active profile against it. Awaited, so the
                // return to Who's Watching comes before Home sees the error.
                _ = try? await fetchProfiles()
            }
            throw error
        }
    }

    nonisolated static func indicatesInvalidProfile(_ error: Error) -> Bool {
        // v2 names a locked profile without a valid X-Profile-Token this way.
        // A missing profile is a plain `not_found`, which v2 does not tell
        // apart from any other missing resource.
        guard case .problem(let problem) = error as? APIv2Error else { return false }
        return problem.identifier == "profile_verification_required"
    }

    private static func indicatesNotFound(_ error: Error) -> Bool {
        guard case .problem(let problem) = error as? APIv2Error else { return false }
        return problem.status == 404 && problem.identifier == "not_found"
    }

    #if os(iOS) || os(tvOS)
    // MARK: - Diagnostics

    /// Stable, coarse reason token for the breadcrumb `reason`; anything
    /// unrecognized is `other`, so no server text leaks. `invalid_profile` is
    /// separate because it triggers profile recovery. Nonisolated: pure, and
    /// called from `Prefetch.finish`.
    nonisolated static func prefetchFailureReason(_ error: Error) -> String {
        if indicatesCancellation(error) { return "cancelled" }
        if let apiError = error as? APIv2Error {
            if indicatesInvalidProfile(apiError) { return "invalid_profile" }
            switch apiError {
            case .serverUpdateRequired:
                return "server_update_required"
            case .problem(let problem):
                return statusReason(problem.status)
            case .httpStatus(let statusCode):
                return statusReason(statusCode)
            default:
                return "decode_failed"
            }
        }
        // v2 reads decode their 2xx bodies outside `mapErrors`, so a
        // malformed body arrives as a bare `DecodingError`, not as
        // `HTTPError.decodingFailed`.
        if error is DecodingError { return "decode_failed" }
        guard let httpError = error as? HTTPError else {
            // URLSession surfaces transport failures as NSError before
            // HTTPClient wraps them; the cancelled case was already claimed
            // above, so anything left in this domain is a real transport
            // failure.
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain { return "network" }
            return "other"
        }
        switch httpError {
        case .serverUrlNotConfigured:
            return "no_server"
        case .requestIdentityChanged, .authorityChanged:
            return "identity_changed"
        case .network(let underlying, _):
            // HTTPClient wraps every transport error, cancellation included,
            // in `.network`; cancellation is not a connectivity failure.
            return indicatesCancellation(underlying) ? "cancelled" : "network"
        case .decodingFailed:
            return "decode_failed"
        case .http(let statusCode, _):
            return statusReason(statusCode)
        case .invalidURL, .invalidResponse:
            return "other"
        }
    }

    /// Bucketed, not verbatim: the status class is what distinguishes "the
    /// server rejected us" from "the server is broken", and the exact code
    /// adds cardinality without adding meaning here.
    nonisolated private static func statusReason(_ statusCode: Int) -> String {
        if statusCode == 401 || statusCode == 403 { return "unauthorized" }
        if (500..<600).contains(statusCode) { return "server_error" }
        return "http_\(statusCode / 100)xx"
    }

    /// `CancellationError`, or `NSURLErrorCancelled` bare or bridged through
    /// `NSError` (often wrapped in `HTTPError.network`).
    nonisolated static func indicatesCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
    #endif

    /// Keep each caller's task and write token together. Only the caller
    /// starting the shared request records its outcome. Callers still check
    /// the relevant owner and generation before finishing the read.
    @MainActor
    private struct Prefetch<Value> {
        private let flight: SharedFetch<Value>
        let task: Task<Value, Error>
        let writeToken: UInt64
        #if os(iOS) || os(tvOS)
        private let phase: String
        private let verbosity: DiagnosticsVerbosity
        private let mark: DispatchTime?
        #endif

        init(
            _ phase: String, sharing flight: SharedFetch<Value>, verbose: Bool = false,
            start: @escaping @MainActor () async throws -> Value
        ) {
            #if os(iOS) || os(tvOS)
            self.phase = phase
            verbosity = verbose ? .verbose : .essential
            mark = flight.isInFlight ? nil : LaunchTimeline.mark()
            #endif
            self.flight = flight
            task = flight.join(start)
            writeToken = flight.writeToken
        }

        @discardableResult
        func finish(value: Value? = nil, error: Error? = nil) -> Bool {
            let first = flight.finish(task, value: value)
            #if os(iOS) || os(tvOS)
            guard let mark else { return first }
            // Generation bumps cancel requests and stay at info level.
            let reason = error.map(StartupContentPrefetcher.prefetchFailureReason(_:))
            let cancelled = reason == "cancelled"
            var attrs: [String: DiagLogAttributeValue] = [
                "phase": .string(phase),
                "duration_ms": .int(LaunchTimeline.milliseconds(since: mark)),
                "outcome": .string(reason == nil ? "success" : (cancelled ? "cancelled" : "failure")),
            ]
            if let reason {
                attrs["reason"] = .string(reason)
            }
            DiagTrace.breadcrumb(
                verbosity,
                level: (reason == nil || cancelled) ? .info : .warning,
                category: .lifecycle,
                tag: "Startup",
                message: "prefetch finished",
                attrs: attrs
            )
            #endif
            return first
        }
    }

    static func prefetchRecommendations() {
        Task {
            try? await fetchRecommendations(using: { try await SiloAPI.shared.recommendationsDiscover() })
        }
    }

    static func fetchRecommendations(
        using read: @escaping @MainActor () async throws -> SectionsResponse,
        currentOwner: () -> CredentialOwnerSnapshot = { SiloAPI.shared.ownerSnapshot },
        publish: (SectionsResponse) -> Void = { _ in }
    ) async throws {
        let generation = profileScopedGeneration
        let owner = currentOwner()
        func validateOwner() throws {
            try validateProfileScopedGeneration(generation)
            guard currentOwner() == owner else { throw CancellationError() }
        }
        let cache = ResponseCache.shared
        let key = CacheKey.recommendations
        for _ in 0..<2 {
            try Task.checkCancellation()
            try validateOwner()
            // Credentials can change before the profile reset reaches the
            // main actor. Never join the previous account's in-flight read.
            if recommendationsOwner != owner {
                recommendations.reset()
                recommendationsOwner = owner
            }
            let prefetch = Prefetch("recommendations", sharing: recommendations, start: read)
            do {
                let response = try await prefetch.task.value
                try validateOwner()
                guard !prefetch.task.isCancelled, !cache.wasInvalidated(key, after: prefetch.writeToken) else {
                    throw CancellationError()
                }
                if prefetch.finish() {
                    cache.set(response, for: key, fetchedAt: prefetch.writeToken)
                    prefetchSectionArtwork(for: response, maxCount: maxSectionArtworkURLs)
                    #if os(tvOS)
                    prefetchRecommendationLogos(for: response)
                    #endif
                }
                if !Task.isCancelled { publish(response) }
                return
            } catch {
                prefetch.finish(error: error)
                try validateOwner()
                // A personal-state change can cancel the fetch or race a completed
                // response. Use the newer rows if available, otherwise rejoin once.
                guard cache.wasInvalidated(key, after: prefetch.writeToken) else { throw error }
                try Task.checkCancellation()
                if let fresh: SectionsResponse = cache.get(key) {
                    publish(fresh)
                    return
                }
            }
        }
        throw CancellationError()
    }

    /// The libraries the active profile browses: every library it can open,
    /// less the ones it hid from navigation (`ui.disabled_library_ids`).
    /// `reusingRecent: false` is for an explicit refresh by the user.
    static func fetchUserLibraries(reusingRecent: Bool = true) async throws -> LibrariesResponse {
        let snapshot = TokenStore.shared.ownerSnapshot
        if librariesOwner != snapshot {
            librariesOwner = snapshot
            librariesRevision &+= 1
            userLibraries.reset()
        }
        let revision = librariesRevision
        let scope = AccountScope.current
        let identity = TokenStore.shared.temporaryOwnerSnapshot == nil ? HTTPRequestIdentity.activeProfile() : nil
        if reusingRecent, let recent = userLibraries.recentValue() { return recent }
        let generation = profileScopedGeneration
        let prefetch = Prefetch("user_libraries", sharing: userLibraries) {
            async let hidden = HiddenLibraryPreference.hiddenLibraryIds(
                requestIdentity: { identity },
                isCurrent: {
                    revision == librariesRevision && snapshot == TokenStore.shared.ownerSnapshot
                        && scope == AccountScope.current && identity != nil
                        && identity == HTTPRequestIdentity.activeProfile()
                        && TokenStore.shared.temporaryOwnerSnapshot == nil
                }
            )
            let response = try await SiloAPI.shared.libraries(requestIdentity: identity)
            return LibrariesResponse(
                libraries: HiddenLibraryPreference.visibleLibraries(response.libraries, hiding: await hidden)
            )
        }
        do {
            let response = try await prefetch.task.value
            try validateProfileScopedGeneration(generation)
            guard revision == librariesRevision, scope == AccountScope.current,
                  snapshot == TokenStore.shared.ownerSnapshot,
                  !ResponseCache.shared.wasInvalidated(CacheKey.userLibraries, after: prefetch.writeToken) else {
                throw CancellationError()
            }
            // Only the first caller to resume announces the refresh; waiters
            // that joined the same request would repeat it.
            let isFirstToLand = prefetch.finish(value: response)
            ResponseCache.shared.set(response, for: CacheKey.userLibraries, fetchedAt: prefetch.writeToken)
            if isFirstToLand {
                let update = LibraryUpdate(scope: scope, revision: revision, response: response)
                NotificationCenter.default.post(name: .userLibrariesDidRefresh, object: update)
            }
            return response
        } catch {
            prefetch.finish(error: error)
            // A cancelled transport can throw URLError instead of CancellationError.
            guard revision == librariesRevision, scope == AccountScope.current,
                  snapshot == TokenStore.shared.ownerSnapshot else { throw CancellationError() }
            throw error
        }
    }

    /// The landing rows plus the first grid page with the library's saved
    /// filter, which is the query the Library tab sends.
    static func prefetchLibraryLanding(libraryId: Int) {
        prefetchLibrarySections(libraryId: libraryId)
        prefetchBrowseFirstPage(
            libraryId: libraryId,
            state: BrowsePrefsStore.shared.savedState(libraryId: libraryId) ?? .none
        )
    }

    static func prefetchLibrarySections(libraryId: Int) {
        Task {
            _ = try? await fetchLibrarySections(libraryId: libraryId)
        }
    }

    #if os(tvOS)
    /// Warm the exact cold path used by a Series root tab: its section payload
    /// plus one initial Series detail. The work is deliberately limited to a
    /// single card and does not fetch cast portraits; Series cast sits below
    /// the first viewport and keeps its existing lazy path.
    static func prefetchTVSeriesLanding(libraryId: Int) {
        guard tvSeriesLandingTasks[libraryId] == nil else { return }
        let generation = profileScopedGeneration

        tvSeriesLandingTasks[libraryId] = Task(priority: .userInitiated) {
            defer {
                // A task from the prior profile must never clear a replacement
                // registered for the same numeric library id.
                if profileScopedGeneration == generation {
                    tvSeriesLandingTasks[libraryId] = nil
                }
            }

            guard let response = try? await fetchLibrarySections(libraryId: libraryId),
                  !Task.isCancelled,
                  profileScopedGeneration == generation,
                  let item = firstSeriesItem(in: response) else { return }

            let key = CacheKey.itemDetail(item.contentId)
            if let _: ItemDetail = ResponseCache.shared.get(key) { return }

            guard let detail = try? await MetadataRequestPool.shared.itemDetail(
                contentId: item.contentId
            ),
            !Task.isCancelled,
            profileScopedGeneration == generation else { return }

            ResponseCache.shared.set(detail, for: key)
        }
    }

    /// Page 1 of the library's Browse grid with its saved filter, cached
    /// under the key the grid hydrates from, and its first posters as bytes.
    /// Bytes only: decoding a grid's worth of 4K posters for a screen the
    /// user may never open would crowd Home out of the decoded-image budget.
    private static func prefetchTVLibraryGrid(_ library: Library) {
        let generation = profileScopedGeneration
        let filter = TVLibraryGridViewModel.savedFilter(libraryId: library.id)
        let query = TVLibraryGridViewModel.firstPageQuery(
            libraryId: library.id,
            libraryType: library.type,
            filter: filter
        )
        let writeToken = ResponseCache.shared.writeToken
        Task {
            guard let page = try? await SiloAPI.shared.catalogPage(query),
                  profileScopedGeneration == generation else { return }
            ResponseCache.shared.set(
                page.response,
                for: CacheKey.tvLibrary(libraryId: library.id, filterKey: filter.cacheKeyFragment),
                fetchedAt: writeToken
            )
            PosterImageCache.prefetchArtworkData(
                uniqueURLs(page.response.items.map(\.posterUrl), limit: maxGridArtworkURLs)
            )
        }
    }

    private static func firstSeriesItem(in response: SectionsResponse) -> SectionItem? {
        for section in response.sections where !section.isFeatured && !section.items.isEmpty {
            if let item = section.items.first(where: { SiloMediaType.isSeries($0.type) }) {
                return item
            }
        }
        return nil
    }
    #endif

    static func fetchLibrarySections(libraryId: Int) async throws -> SectionsResponse {
        try await fetchLibrarySectionsRead(libraryId: libraryId).response
    }

    /// Share the in-flight fetch while retaining its owner for follow-up section paging.
    static func fetchLibrarySectionsRead(libraryId: Int) async throws -> APIv2LibrarySectionsRead {
        let profileGeneration = profileScopedGeneration
        for attempt in 0..<3 {
            try Task.checkCancellation()
            let libraryGeneration = librarySectionsGeneration[libraryId, default: 0]
            do {
                return try await fetchLibrarySectionsRead(
                    libraryId: libraryId,
                    profileGeneration: profileGeneration,
                    libraryGeneration: libraryGeneration
                )
            } catch where profileScopedGeneration == profileGeneration
                && librarySectionsGeneration[libraryId, default: 0] != libraryGeneration {
                // A layout save or derived-list invalidation superseded this
                // library's in-flight read. Retry up to the bound so repeated
                // concurrent invalidations return a retryable error instead of
                // spinning indefinitely or publishing stale rows.
                if attempt == 2 {
                    throw URLError(.cannotLoadFromNetwork)
                }
            }
        }
        throw URLError(.cannotLoadFromNetwork)
    }

    private static func fetchLibrarySectionsRead(
        libraryId: Int,
        profileGeneration: Int,
        libraryGeneration: Int
    ) async throws -> APIv2LibrarySectionsRead {
        let flight = librarySections[libraryId] ?? {
            let flight = SharedFetch<APIv2LibrarySectionsRead>()
            librarySections[libraryId] = flight
            return flight
        }()
        // Verbose: this runs on the landing prefetch and again on every browse
        // navigation. The library id is not recorded; it identifies the
        // user's own content.
        let prefetch = Prefetch("library_sections", sharing: flight, verbose: true) {
            try await SiloAPI.shared.librarySections(libraryId: libraryId)
        }
        do {
            let read = try await prefetch.task.value
            // Sections belong to the profile they were fetched for. Never
            // cache or show them once the session acts as someone else.
            let isCurrentOwner = await SiloAPI.shared.isCurrentOwner(read.auth)
            try validateProfileScopedGeneration(profileGeneration)
            try validateLibrarySectionsGeneration(libraryGeneration, libraryId: libraryId)
            guard isCurrentOwner else { throw HTTPError.requestIdentityChanged }
            prefetch.finish()
            ResponseCache.shared.set(read.response, for: CacheKey.librarySections(libraryId), fetchedAt: prefetch.writeToken)
            prefetchSectionArtwork(for: read.response, maxCount: maxSectionArtworkURLs)
            return read
        } catch {
            prefetch.finish(error: error)
            throw error
        }
    }

    static func prefetchBrowseFirstPage(libraryId: Int?, state: CatalogFilterState = .none) {
        Task {
            _ = try? await fetchBrowseFirstPage(libraryId: libraryId, state: state)
        }
    }

    /// What a library holds, for its browse queries. Movies when the library
    /// isn't in the profile's list.
    static func browseMediaType(libraryId: Int?) async -> BrowseMediaType {
        guard let libraryId else { return .movie }
        var libraries = (ResponseCache.shared.get(CacheKey.userLibraries) as LibrariesResponse?)?.libraries
        if libraries?.contains(where: { $0.id == libraryId }) != true {
            libraries = (try? await fetchUserLibraries())?.libraries
        }
        return libraries?.first(where: { $0.id == libraryId }).map { BrowseMediaType.from(libraryType: $0.type) } ?? .movie
    }

    /// Page 1 of a browse grid. The page carries the continuation the grid
    /// uses for page 2, so the prefetch and the live grid share one query.
    static func fetchBrowseFirstPage(
        libraryId: Int?,
        state: CatalogFilterState = .none,
        mediaScope: LibraryMediaScope? = nil
    ) async throws -> CatalogListPage {
        let generation = profileScopedGeneration
        let key = CacheKey.browse(libraryId: libraryId, filterKey: state.cacheKeyFragment, mediaScope: mediaScope?.rawValue)
        let flight = browseFirstPages[key] ?? {
            let flight = SharedFetch<CatalogListPage>()
            browseFirstPages[key] = flight
            return flight
        }()
        // Verbose for the same reason as `library_sections`; the cache key
        // (library id plus the user's filter selections) is never logged.
        let prefetch = Prefetch("browse_first_page", sharing: flight, verbose: true) {
            // iOS omits `type` (library_id already scopes the page), except a
            // books library's and a mixed library's Movies/Series navigation
            // scope, which is independent of optional filter groups. Later
            // pages follow this page's continuation, which retains it.
            let query = CatalogQueryBuilder.build(
                state,
                libraryId: libraryId,
                mediaType: await browseMediaType(libraryId: libraryId),
                limit: browsePageSize,
                includeType: false,
                enforcedScope: mediaScope
            )
            return try await SiloAPI.shared.catalogPage(query)
        }
        do {
            let page = try await prefetch.task.value
            try validateProfileScopedGeneration(generation)
            prefetch.finish()
            ResponseCache.shared.set(page.response, for: key, fetchedAt: prefetch.writeToken)
            prefetchBrowseArtwork(for: page.response)
            return page
        } catch {
            prefetch.finish(error: error)
            throw error
        }
    }

    /// The returned task ends when the server has answered, or failed to, for
    /// what the first screen draws: Home's rows and the badges on its cards.
    @discardableResult
    static func prefetchAuthenticatedContent() -> Task<Void, Never> {
        ResponseCache.shared.seedFromSnapshots()
        let firstScreen = Task {
            async let rows = try? fetchHomeSections()
            async let badges = OverlayPrefsStore.shared.hydrateIfNeeded()
            _ = await (rows, badges)
        }
        prefetchRecommendations()
        prefetchLibraryTabLandings()
        return firstScreen
    }

    /// Opens the startup prefetch block. The individual fetches below report
    /// their own outcomes but complete out of order and off the launch chain,
    /// so without this line a reader cannot tell whether a missing outcome
    /// means the fetch failed silently or was never started for this route.
    static func prefetchForInitialRoute(_ state: AppRouter.AuthState) {
        #if os(iOS) || os(tvOS)
        DiagTrace.breadcrumb(
            .essential,
            category: .lifecycle,
            tag: "Startup",
            message: "route prefetch started",
            attrs: [
                "phase": .string("prefetch"),
                "state": .string(state.diagnosticsState),
            ]
        )
        #endif
        switch state {
        case .authenticated:
            prefetchAuthenticatedContent()
            // The root top bar renders the active profile's avatar right
            // after launch. Warm the list here (cold launch only) so it
            // doesn't fill in late; sign-in / profile-selection flows have
            // just fetched profiles, so they don't need this.
            prefetchProfiles()
        case .needsProfile:
            prefetchProfiles()
        case .loading, .needsServerSetup, .needsLogin, .serverRecovery, .needsPasswordChange:
            break
        }
    }

    /// Warm the landing of each library tab, for the library that tab opens
    /// on, resolved the way the tab itself resolves it.
    private static func prefetchLibraryTabLandings() {
        Task {
            guard let response = try? await fetchUserLibraries() else { return }
            #if os(tvOS)
            var gridLibraryIds = Set<Int>()
            for type in [TVLibraryTabType.movies, .series] {
                let candidates = response.libraries
                    .filter { type.matches($0) }
                    .sorted { ($0.sortOrder ?? Int.max, $0.id) < ($1.sortOrder ?? Int.max, $1.id) }
                guard let library = TVLibraryScopeStore.shared.resolvedLibrary(for: type, in: candidates) else {
                    continue
                }
                if type == .series {
                    prefetchTVSeriesLanding(libraryId: library.id)
                } else {
                    prefetchLibrarySections(libraryId: library.id)
                }
                // A mixed library sits under both tabs; warm its grid once.
                if gridLibraryIds.insert(library.id).inserted {
                    prefetchTVLibraryGrid(library)
                }
            }
            #else
            let storageKey = librarySelectionStorageKey(fixedLibraryId: nil)
            if let libraryId = resolvedLibraryIdForRoot(
                response.libraries,
                fixedLibraryId: nil,
                showAudiobooks: AppNavPreferences.shared.showAudiobooks,
                storedLibraryId: storedLibrarySelectionId(for: storageKey)
            ) {
                prefetchLibraryLanding(libraryId: libraryId)
            }
            #endif
        }
    }

    /// Home renders under the startup splash and loads what it shows. Warm
    /// the bytes of the leading cards of its rows, and the first card's
    /// marquee logo, so scrolling and focus moves paint from local data.
    private static func prefetchHomeArtwork(for response: SectionsResponse) {
        let sections = response.sections.filter { !$0.items.isEmpty }
        PosterImageCache.prefetchArtworkData(homeArtworkURLs(for: sections))
        #if os(tvOS)
        // A profile that turned title art off never shows the logo.
        if TitleArtPreferences.shared.showsTitleArt,
           let logo = normalizedURL(from: sections.first?.items.first?.logoUrl) {
            PosterImageCache.prefetchTitleLogos([logo])
        }
        #endif
    }

    /// Rows hold up to 100 items, so each row contributes only its first
    /// screen; otherwise the budget would go to the first row's far end.
    static func homeArtworkURLs(for sections: [ResolvedSection]) -> [URL] {
        let cards = sections.lazy.flatMap { section in
            let items = section.items.prefix(ArtworkLookahead.cardsAhead)
            #if os(tvOS)
            let layout = SectionRow.layout(for: section)
            return items.lazy.map { rowCardArtwork(for: $0, in: section, layout: layout)?.url }
            #else
            return items.lazy.map { HomeFeedRow.cardArtwork(for: $0, in: section, cardWidths: nil)?.url }
            #endif
        }
        return uniqueURLs(cards, limit: maxHomeArtworkURLs)
    }

    /// Landing rows of a tab the user has not opened yet: decode their first
    /// posters at the size the row cards draw them, and warm episode stills
    /// as bytes.
    private static func prefetchSectionArtwork(for response: SectionsResponse, maxCount: Int) {
        var posters: [CardArtwork] = []
        var seenPosters = Set<String>()
        var stills: [URL] = []
        var seenStills = Set<URL>()
        for section in response.sections where !section.isFeatured && !section.items.isEmpty {
            if posters.count == maxCount && stills.count == maxCount { break }
            let layout = SectionRow.layout(for: section)
            for item in section.items {
                if (layout == .thumbnail ? stills.count : posters.count) == maxCount { break }
                guard let card = rowCardArtwork(for: item, in: section, layout: layout) else { continue }
                if layout == .thumbnail {
                    if let url = normalizedURL(from: card.url), seenStills.insert(url).inserted { stills.append(url) }
                } else if !card.url.isEmpty, seenPosters.insert(card.url).inserted {
                    posters.append(card)
                }
            }
        }
        PosterImageCache.prefetchArtwork(posters)
        PosterImageCache.prefetchArtworkData(stills)
    }

    private static func rowCardArtwork(for item: SectionItem, in section: ResolvedSection, layout: MediaRowLayout) -> CardArtwork? {
        #if os(tvOS)
        return MediaRow.cardArtwork(for: item, layout: layout, cardWidth: SiloTheme.Skyline.densePosterCardWidth)
        #else
        if section.isContinueWatchingSection {
            return HomeFeedRow.cardArtwork(for: item, in: section, cardWidths: nil)
        }
        return MediaRow.cardArtwork(
            for: item,
            layout: layout,
            cardWidth: nil,
            thumbnailCardWidth: SectionRow.thumbnailCardWidth
        )
        #endif
    }

    #if os(tvOS)
    /// Match `RecommendationsViewModel` ordering so the first two rows the
    /// user can actually focus are the ones whose logo art is ready first.
    private static func prefetchRecommendationLogos(for response: SectionsResponse) {
        // A profile that turned title art off never shows these logos.
        guard TitleArtPreferences.shared.showsTitleArt else { return }
        let nonEmpty = response.sections.filter { !$0.items.isEmpty }
        let forYou = nonEmpty.filter { $0.title.lowercased() == "for you" }
        let others = nonEmpty.filter { $0.title.lowercased() != "for you" }
        let logos = (forYou + others).prefix(2).flatMap { $0.items.prefix(8).map(\.logoUrl) }
        PosterImageCache.prefetchTitleLogos(uniqueURLs(logos, limit: maxRecommendationLogoURLs))
    }
    #endif

    private static func prefetchBrowseArtwork(for response: CatalogResponse) {
        var seen = Set<String>()
        var cards: [CardArtwork] = []
        for item in response.items {
            guard let url = item.posterUrl, !url.isEmpty, seen.insert(url).inserted else { continue }
            cards.append(CardArtwork(
                url: url,
                pointSize: MediaCard.artworkSize(cardWidthOverride: nil)
            ))
            if cards.count == maxBrowseArtworkURLs { break }
        }
        PosterImageCache.prefetchArtwork(cards)
    }

    private static func prefetchProfileArtwork(for profiles: [UserProfile]) {
        // Same precedence as the avatar view: the server-resolved URL first,
        // then the client-side resolution of the raw ref.
        let avatars = profiles.map { profile -> String? in
            if let serverURL = ProfileAvatarResolver.serverResolvedImageURL(profile.avatarImageUrl) {
                return serverURL
            }
            guard let avatar = profile.avatarEmoji?.trimmingCharacters(in: .whitespacesAndNewlines),
                  ProfileAvatarResolver.isImage(avatar) else { return nil }
            return ProfileAvatarResolver.imageURL(for: avatar)
        }
        PosterImageCache.prefetchArtworkData(uniqueURLs(avatars, limit: maxProfileArtworkURLs))
    }

    /// Up to `limit` distinct, valid absolute URLs, in order.
    private static func uniqueURLs(_ strings: some Sequence<String?>, limit: Int) -> [URL] {
        var urls: [URL] = []
        var seen = Set<URL>()
        for string in strings {
            guard let url = normalizedURL(from: string), seen.insert(url).inserted else { continue }
            urls.append(url)
            if urls.count >= limit { break }
        }
        return urls
    }

    private static func validateProfileScopedGeneration(_ generation: Int) throws {
        guard profileScopedGeneration == generation else {
            throw CancellationError()
        }
    }

    private static func validateHomeSectionsGeneration(_ generation: Int) throws {
        guard homeSectionsGeneration == generation else {
            throw CancellationError()
        }
    }

    private static func validateLibrarySectionsGeneration(_ generation: Int, libraryId: Int) throws {
        guard librarySectionsGeneration[libraryId, default: 0] == generation else {
            throw CancellationError()
        }
    }

    private static func validateProfilesGeneration(_ generation: Int) throws {
        guard profilesGeneration == generation else {
            throw CancellationError()
        }
    }

    private static func normalizedURL(from urlString: String?) -> URL? {
        guard let trimmed = urlString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme != nil else {
            return nil
        }
        return url
    }
}

/// One request shared by every concurrent caller, and optionally reused for a
/// short window after it lands. Callers validate their own generation after
/// awaiting and report back through `finish`.
@MainActor
final class SharedFetch<Value> {
    private var task: Task<Value, Error>?
    /// `ResponseCache.writeToken` when the in-flight request started. A
    /// caller that joins later caches the result under this token, not its own.
    private(set) var writeToken: UInt64 = 0
    private var landed: (value: Value, at: ContinuousClock.Instant)?
    private let reuseWindow: Duration

    init(reuseWindow: Duration = .zero) {
        self.reuseWindow = reuseWindow
    }

    var isInFlight: Bool { task != nil }

    func recentValue() -> Value? {
        guard let landed, ContinuousClock.now - landed.at < reuseWindow else { return nil }
        return landed.value
    }

    func join(_ start: @escaping @MainActor () async throws -> Value) -> Task<Value, Error> {
        if let task { return task }
        writeToken = ResponseCache.shared.writeToken
        let task = Task { try await start() }
        self.task = task
        return task
    }

    /// Clears the slot if `task` still owns it and remembers a successful
    /// `value` for reuse. Returns whether this call cleared the slot, which is
    /// true only for the first caller to resume.
    @discardableResult
    func finish(_ task: Task<Value, Error>, value: Value?) -> Bool {
        guard self.task == task else { return false }
        self.task = nil
        if let value, reuseWindow > .zero {
            landed = (value, .now)
        }
        return true
    }

    func reset() {
        task?.cancel()
        task = nil
        landed = nil
    }
}
