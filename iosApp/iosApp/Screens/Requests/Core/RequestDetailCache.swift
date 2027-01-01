import Foundation

/// Session memory for request detail pages, so opening a title the app has
/// already seen paints its final layout on the first frame instead of
/// building itself as reads land.
///
/// It holds two things, keyed by media type + TMDB id:
/// - the title detail (`RequestMediaDetail`) from the last read or prefetch;
/// - the signed-in user's own request records, from every `/requests/mine`
///   read — the status is known before the page asks.
///
/// A tap seeds it too: a card carries enough of the title for a
/// provisional page when no detail has been read yet. Every page still
/// refreshes from the server; this only decides the first frame.
///
/// Profile-scoped: `RequestsEventBus.reset()` clears it on sign-out and
/// profile or server switches.
@MainActor
final class RequestDetailCache {
    static let shared = RequestDetailCache()

    /// Tests use their own instance; the app shares one.
    init() {}

    struct Key: Hashable {
        let mediaType: RequestMediaType
        let tmdbId: Int
    }

    private var details: [Key: RequestMediaDetail] = [:]
    private var detailOrder: [Key] = []
    private var ownRecords: [Key: MediaRequest] = [:]
    private var seeds: [Key: RequestMediaResult] = [:]
    /// Cards already on screen may seed the page again before a fresh read.
    private var awaitingRefresh: Set<Key> = []
    /// A card already on screen can predate a confirmed notification change.
    private var seedUpdates: [Key: RequestTitleStateUpdate] = [:]
    // Both a confirmed write and a refresh supersede older list reads.
    // Only a refresh leaves the record unknown.
    private var changedAt: [Key: ContinuousClock.Instant] = [:]
    private var invalidated: Set<Key> = []
    // A deleted failure may share its title with a different, live request.
    private var removedAt: [String: ContinuousClock.Instant] = [:]
    private var latestMineStartedAt: ContinuousClock.Instant?
    private static let unknownRequest = RequestState(
        status: nil, state: nil, requestable: false, reason: nil, requestId: nil
    )
    /// Titles waiting to be warmed, shared by every list that asked.
    private var prefetchQueue: [(key: Key, api: SiloAPI)] = []
    private var prefetchTask: Task<Void, Never>?
    /// Bumped by `clear()`: a drain from the previous session stops at its
    /// next step instead of consuming the next session's queue.
    private var generation = 0

    /// Bounded so a long browsing session can't grow without limit.
    private static let detailLimit = 80
    /// Rows warmed per list read: roughly the first screenful and a bit.
    static let prefetchCount = 10

    // MARK: - Reads

    func needsRefresh(_ key: Key) -> Bool { awaitingRefresh.contains(key) }

    func needsOwnRecordRefresh(_ key: Key) -> Bool { invalidated.contains(key) }

    /// The page also derives progress and Cancel directly from this record.
    func ownRecord(_ key: Key) -> MediaRequest? {
        awaitingRefresh.contains(key) ? nil : ownRecords[key]
    }

    /// A page to show before the detail read answers: the cached detail, or
    /// one built from what a card or record already carried.
    func firstFrameDetail(_ key: Key) -> RequestMediaDetail? {
        if let detail = details[key] { return detail }
        if let seed = seeds[key] { return Self.provisionalDetail(from: seed) }
        if let record = ownRecords[key] {
            return Self.provisionalDetail(from: record, awaitingRefresh: awaitingRefresh.contains(key))
        }
        return nil
    }

    // MARK: - Writes

    func store(_ detail: RequestMediaDetail, startedAt: ContinuousClock.Instant = .now) {
        let key = Key(mediaType: detail.mediaType, tmdbId: detail.tmdbId)
        // Drop a contradicted record before another page can open, even if
        // /mine is slow or fails. A finished download awaiting import is
        // legitimately absent from the title. Never discard a newer write.
        let request = detail.request
        if let own = ownRecords[key], own.outcome == .active, own.status != .completed,
           changedAt[key].map({ $0 <= startedAt }) ?? true,
           latestMineStartedAt.map({ $0 <= startedAt }) ?? true,
           request.requestId != own.id || (own.status == .pending && request.status != .pending) {
            ownRecords.removeValue(forKey: key)
            changedAt[key] = startedAt
            if request.status == nil || request.requestId == own.id { invalidated.insert(key) }
        }
        awaitingRefresh.remove(key)
        seedUpdates.removeValue(forKey: key)
        seeds[key]?.request = detail.request
        details[key] = detail
        detailOrder.removeAll { $0 == key }
        detailOrder.append(key)
        if detailOrder.count > Self.detailLimit {
            details.removeValue(forKey: detailOrder.removeFirst())
        }
    }

    func hasCurrentOwnRecords(for key: Key) -> Bool {
        !invalidated.contains(key)
    }

    /// A complete `/requests/mine` read. Replaces what was known, so a
    /// cancelled request no longer seeds a page.
    func storeOwnRecords(_ records: [MediaRequest], startedAt: ContinuousClock.Instant) {
        // Each read covers the entire list. An earlier one cannot improve
        // on a later successful snapshot, even for an absent record.
        if let latestMineStartedAt, startedAt < latestMineStartedAt { return }
        latestMineStartedAt = startedAt
        removedAt = removedAt.filter { $0.value > startedAt }
        let retained = removedAt.isEmpty ? records : records.filter { removedAt[$0.id] == nil }
        let byTitle = Dictionary(grouping: retained) { Key(mediaType: $0.mediaType, tmdbId: $0.tmdbId) }
        var snapshot = byTitle.compactMapValues(Self.currentRecord)
        changedAt = changedAt.filter { $0.value > startedAt }
        invalidated.formIntersection(changedAt.keys)
        for key in changedAt.keys { snapshot[key] = ownRecords[key] }
        ownRecords = snapshot
    }

    /// The one of a title's requests that speaks for it: the newest active
    /// one, otherwise the newest overall. Nil when that newest one was
    /// cancelled, so an older decline or failure doesn't come back.
    static func currentRecord(among records: [MediaRequest]) -> MediaRequest? {
        let older: (MediaRequest, MediaRequest) -> Bool = { $0.createdAt < $1.createdAt }
        if let active = records.filter({ $0.outcome == .active }).max(by: older) { return active }
        guard let newest = records.max(by: older), newest.outcome != .cancelled else { return nil }
        return newest
    }

    func storeOwnRecord(_ record: MediaRequest) {
        let key = Key(mediaType: record.mediaType, tmdbId: record.tmdbId)
        if record.outcome == .cancelled {
            // The cancellation is known, but only a fresh title can tell
            // whether the viewer still has quota for another request.
            invalidateRequestState(key)
        } else {
            changedAt[key] = .now
            ownRecords[key] = record
            if awaitingRefresh.remove(key) != nil {
                details[key]?.request = RequestState(from: record)
                seeds[key]?.request = RequestState(from: record)
            }
        }
        invalidated.remove(key)
    }

    /// The user removed their request: it no longer seeds the title's page.
    func forgetOwnRecord(_ record: MediaRequest) {
        let key = Key(mediaType: record.mediaType, tmdbId: record.tmdbId)
        removedAt[record.id] = .now
        if ownRecords[key]?.id == record.id { ownRecords.removeValue(forKey: key) }
    }

    /// A title read can confirm the follow but not the viewer's record.
    /// Keep its title and artwork without restoring Cancel before /mine.
    func invalidateRequestState(_ key: Key) {
        changedAt[key] = .now
        invalidated.insert(key)
        awaitingRefresh.insert(key)
        seedUpdates.removeValue(forKey: key)
        if let record = ownRecords.removeValue(forKey: key), details[key] == nil, seeds[key] == nil {
            seeds[key] = RequestMediaResult(
                mediaType: record.mediaType, tmdbId: record.tmdbId, title: record.title,
                year: record.year, overview: record.overview, posterPath: record.posterPath,
                backdropPath: record.backdropPath, releaseDate: nil, voteAverage: nil,
                availability: .missing, libraryContentId: nil, request: Self.unknownRequest
            )
        }
        details[key]?.request = Self.unknownRequest
        seeds[key]?.request = Self.unknownRequest
    }

    /// A follow toggle: the next first frame of the title, from the cached
    /// detail or a card's seed, shows the new state.
    func applyTitleState(_ update: RequestTitleStateUpdate) {
        let key = Key(mediaType: update.mediaType, tmdbId: update.tmdbId)
        if awaitingRefresh.contains(key) {
            guard update.request != nil, !update.followingOnly, details[key] != nil || seeds[key] != nil else { return }
            awaitingRefresh.remove(key)
        }
        if let current = details[key]?.request { details[key]?.request = update.applying(to: current) }
        if let current = seeds[key]?.request {
            if update.followingOnly, update.request?.requestId != current.requestId { return }
            seeds[key]?.request = update.applying(to: current)
        }
        // A season card can change notifications before the first
        // recommendation for this title opens the detail page.
        seedUpdates[key] = update
    }

    /// The title's request state as the app last read it: from its cached
    /// detail, else a card's seed.
    func requestState(mediaType: RequestMediaType, tmdbId: Int) -> RequestState? {
        let key = Key(mediaType: mediaType, tmdbId: tmdbId)
        return details[key]?.request ?? seeds[key]?.request
    }

    func seed(_ result: RequestMediaResult) {
        let key = Key(mediaType: result.mediaType, tmdbId: result.tmdbId)
        var seed = result
        if awaitingRefresh.contains(key) {
            seed.request = Self.unknownRequest
        } else if let update = seedUpdates[key] {
            seed.request = seeds[key]?.request ?? update.applying(to: result.request)
        }
        seeds[key] = seed
    }

    func clear() {
        latestMineStartedAt = .now
        changedAt.removeAll()
        removedAt.removeAll()
        invalidated.removeAll()
        generation &+= 1
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchQueue.removeAll()
        details.removeAll()
        detailOrder.removeAll()
        ownRecords.removeAll()
        seeds.removeAll()
        awaitingRefresh.removeAll()
        seedUpdates.removeAll()
    }

    // MARK: - Prefetch

    /// Warms detail and artwork for the first rows of a list, one read at a
    /// time and only for titles not already cached, so opening any of them
    /// lands on the finished page. Lists that load together share one
    /// queue, so a later list adds its titles instead of dropping an
    /// earlier list's.
    func prefetch(_ records: [MediaRequest], api: SiloAPI = .shared) {
        let keys = records
            .map { Key(mediaType: $0.mediaType, tmdbId: $0.tmdbId) }
            .filter { details[$0] == nil && ($0.mediaType == .movie || $0.mediaType == .series) }
        var seen = Set<Key>()
        let unique = keys.filter { seen.insert($0).inserted }
        let queued = Set(prefetchQueue.map(\.key))
        let batch = unique.prefix(Self.prefetchCount).filter { !queued.contains($0) }
        guard !batch.isEmpty else { return }

        Self.warmArtwork(records.prefix(Self.prefetchCount).flatMap {
            [($0.backdropPath, .backdrop), ($0.posterPath, .poster)]
        })
        prefetchQueue.append(contentsOf: batch.map { (key: $0, api: api) })
        guard prefetchTask == nil else { return }
        prefetchTask = Task { [weak self] in
            await self?.drainPrefetchQueue()
        }
    }

    private func drainPrefetchQueue() async {
        let session = generation
        while !Task.isCancelled, session == generation, !prefetchQueue.isEmpty {
            let (key, api) = prefetchQueue.removeFirst()
            guard details[key] == nil else { continue }
            let bus = RequestsEventBus.shared
            let lookup = bus.beginTitleLookup(key)
            defer { bus.finishTitleLookup(lookup) }
            guard let detail = try? await api.requestsDetail(mediaType: key.mediaType, tmdbId: key.tmdbId),
                  !Task.isCancelled, session == generation, bus.isTitleLookupCurrent(lookup),
                  details[key] == nil else { continue }
            store(detail, startedAt: lookup.startedAt)
            Self.warmArtwork([(detail.backdropPath, .backdrop)])
        }
        // `clear()` already dropped a cancelled task; a new one may run.
        if !Task.isCancelled, session == generation { prefetchTask = nil }
    }

    /// Pulls artwork bytes into the shared disk cache, so the detail hero
    /// decodes locally at whatever size it asks for.
    private static func warmArtwork(_ artwork: [(path: String?, size: RequestImageSize)]) {
        #if !os(macOS)
        let urls = artwork.compactMap { path, size in
            RequestImageURL.build(path, size: size).flatMap(URL.init(string:))
        }
        PosterImageCache.prefetchArtworkData(urls)
        #endif
    }

    // MARK: - Provisional detail

    static func provisionalDetail(from result: RequestMediaResult) -> RequestMediaDetail {
        RequestMediaDetail(
            mediaType: result.mediaType, tmdbId: result.tmdbId, imdbId: nil, tvdbId: nil,
            title: result.title, tagline: nil, overview: result.overview,
            posterPath: result.posterPath, backdropPath: result.backdropPath,
            releaseDate: result.releaseDate, year: result.year, runtime: nil, genres: nil,
            voteAverage: result.voteAverage, voteCount: nil, contentRating: nil,
            numberOfSeasons: nil, numberOfEpisodes: nil, networks: nil, director: nil,
            creators: nil, recommendations: nil, availability: result.availability,
            libraryContentId: result.libraryContentId, request: result.request
        )
    }

    private static func provisionalDetail(from record: MediaRequest, awaitingRefresh: Bool) -> RequestMediaDetail {
        RequestMediaDetail(
            mediaType: record.mediaType, tmdbId: record.tmdbId, imdbId: nil, tvdbId: nil,
            title: record.title, tagline: nil, overview: record.overview,
            posterPath: record.posterPath, backdropPath: record.backdropPath,
            releaseDate: nil, year: record.year, runtime: nil, genres: nil,
            voteAverage: nil, voteCount: nil, contentRating: nil,
            numberOfSeasons: nil, numberOfEpisodes: nil, networks: nil, director: nil,
            creators: nil, recommendations: nil,
            availability: !awaitingRefresh && record.state == .available ? .available : .missing,
            libraryContentId: awaitingRefresh ? nil : record.libraryContentId,
            request: awaitingRefresh ? unknownRequest : RequestState(
                status: record.status,
                state: record.state,
                requestable: false,
                reason: "already_requested",
                requestId: record.id
            )
        )
    }
}
