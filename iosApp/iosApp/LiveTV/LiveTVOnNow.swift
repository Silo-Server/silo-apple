import Foundation

extension String {
    var liveTVNonblank: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}

extension LiveTVOnNowItem {
    /// The server may leave gaps between playable slots. Never advance a
    /// clip early, or keep the previous one on screen past its end.
    func at(_ instant: Date) -> Self {
        let following = upcoming ?? [next].compactMap { $0 }
        let slots = [now].compactMap { $0 } + following
        var result = self
        result.now = slots.first { $0.program.startAt <= instant && instant < $0.program.endAt }
        result.next = following.first { $0.program.startAt > instant }
        return result
    }
}

/// One whole read of `GET /api/v2/tv/on-now`: every listed channel with what
/// is on air and what follows, as of one instant on the server.
struct LiveTVOnNow: Equatable, Sendable {
    /// Where these rows begin in the list. More than zero for a long lineup
    /// that was opened on a channel far down.
    var startOffset = 0
    var hasMoreChannels = false
    var searchPartial = false
    var items: [LiveTVOnNowItem]
    var lineupRevision: String
    /// What the search matched. Programs start and end without a new ``lineupRevision``.
    var searchRevision: String? = nil
    var timezone: String
    var utcOffsetSeconds: Int?
    /// The server's time the read is for, and this device's when its first
    /// page arrived.
    var serverTime: Date
    var receivedAt: Date

    func item(for channelId: String) -> LiveTVOnNowItem? {
        items.first { $0.channel.id == channelId }
    }
}

struct LiveTVOnNowRequest: Equatable, Sendable {
    var collectionId: String? = nil
    /// A group and a kind also scope complete reads on clients with local search.
    var scope: LiveTVListing? = nil
    var listing: LiveTVListing? = nil
    var favoritesOnly = false
    var backdropWidth: Int? = nil
}

/// Reads on-now whole, one page after the other. No cursor is kept for
/// later: a cursor lasts five minutes and belongs to one lineup revision.
enum LiveTVOnNowLoader {
    static let pageLimit = 100
    /// Only a read of scheduled channels alone has no row limit, and the server
    /// holds at most 500 of them: five pages. Past this it is repeating itself.
    static let maxPages = 50

    @MainActor
    static func load(
        _ request: LiveTVOnNowRequest,
        now: () -> Date = Date.init,
        readPage: (LiveTVOnNowQuery) async throws -> LiveTVOnNowPage
    ) async throws -> LiveTVOnNow {
        // The items read before a refused cursor belong to a lineup that is gone.
        try await LiveTVGuideLoader.restarting { try await read(request, now: now, readPage: readPage) }
    }

    @MainActor
    private static func read(
        _ request: LiveTVOnNowRequest,
        now: () -> Date,
        readPage: (LiveTVOnNowQuery) async throws -> LiveTVOnNowPage
    ) async throws -> LiveTVOnNow {
        var result: LiveTVOnNow?
        var seen: Set<String> = []
        var seenCursors: Set<String> = []
        var cursor: String?
        var pages = 0
        repeat {
            try Task.checkCancellation()
            pages += 1
            let page = try await readPage(LiveTVOnNowQuery(
                limit: min(pageLimit, request.listing.map { $0.rowLimit - seen.count } ?? pageLimit),
                cursor: cursor, collectionId: request.collectionId,
                listing: request.listing ?? request.scope,
                favoritesOnly: request.favoritesOnly, backdropWidth: request.backdropWidth
            ))
            if let result {
                guard page.lineupRevision == result.lineupRevision, page.searchRevision == result.searchRevision else {
                    throw LiveTVGuideLoader.ReadError.revisionChanged
                }
            } else {
                result = LiveTVOnNow(
                    startOffset: page.position?.offset ?? request.listing?.offset ?? 0,
                    items: [], lineupRevision: page.lineupRevision, searchRevision: page.searchRevision, timezone: page.timezone,
                    utcOffsetSeconds: page.utcOffsets?.first?.utcOffsetSeconds,
                    serverTime: page.serverTime, receivedAt: now()
                )
            }
            if page.searchPartial == true { result?.searchPartial = true }
            for item in page.items where seen.insert(item.channel.id).inserted && item.channel.supportsPlayback {
                result?.items.append(item)
            }
            let hasMore = page.page?.hasMore == true
            if let listing = request.listing, seen.count >= listing.rowLimit {
                result?.hasMoreChannels = hasMore
                break
            }
            cursor = hasMore ? page.page?.nextCursor : nil
            // More was promised with no way to ask for it, or the server is
            // repeating itself: a lineup with channels missing is not shown.
            if hasMore, cursor == nil { throw LiveTVGuideLoader.ReadError.pagingDidNotEnd }
            if let cursor, pages >= max(maxPages, request.listing?.rowLimit ?? 0) || !seenCursors.insert(cursor).inserted {
                throw LiveTVGuideLoader.ReadError.pagingDidNotEnd
            }
        } while cursor != nil
        // The loop runs at least once, so there is a result.
        return result!
    }
}

/// What one On Now card says, worked out from one item. The view adds the
/// words and the pictures.
struct LiveTVOnNowCard: Equatable, Identifiable {
    enum State: Equatable {
        case onAir
        /// Nothing the profile may play is on: nothing scheduled, the file
        /// is gone or it is withheld. The three are not told apart.
        case nothingOn
    }

    /// The channel is on, and no guide listing says with what.
    let isUnlisted: Bool
    /// The later program a search found the channel by.
    let found: UpNext?

    struct Episode: Equatable {
        let season: Int?
        let number: Int?
        let title: String?
    }

    struct UpNext: Equatable {
        let start: Date
        let title: String
    }

    let channel: LiveTVChannel
    let state: State
    /// The series' title for an episode, else the movie's. Nil when nothing is on.
    let heading: String?
    let episode: Episode?
    /// A movie's genres and year, for its second line.
    let genres: [String]
    let year: Int?
    let rating: String?
    let runtimeMinutes: Int?
    let start: Date?
    let end: Date?
    let overview: String?
    let backdropUrl: String?
    let backdropThumbhash: String?
    private(set) var posterUrl: String?
    let posterThumbhash: String?
    let upNext: UpNext?
    /// The guide block of what is on, for the details view and for Watch.
    let block: LiveTVGuideBlock?

    var id: String { channel.id }

    init(_ item: LiveTVOnNowItem) {
        channel = item.channel
        let summary = item.now?.summary
        isUnlisted = item.now?.program.hasListing == false
        found = item.channel.matched?.upcoming
        if isUnlisted {
            // Its title is the channel's name and its end is not an end.
            state = .onAir
            heading = nil
            episode = nil
            genres = []
            year = nil
            rating = nil
            runtimeMinutes = nil
            start = nil
            end = nil
            overview = nil
            backdropUrl = nil
            backdropThumbhash = nil
            posterUrl = nil
            posterThumbhash = nil
            block = nil
        } else if let program = item.now?.program {
            state = .onAir
            heading = summary?.heading ?? program.title
            let isEpisode = summary?.type == "episode" || program.seasonNumber != nil || program.episodeNumber != nil
            episode = isEpisode ? Episode(
                season: summary?.seasonNumber ?? program.seasonNumber,
                number: summary?.episodeNumber ?? program.episodeNumber,
                // An episode's own title; the heading is its series'.
                title: (summary?.seriesTitle != nil ? summary?.title : nil) ?? program.subtitle
            ) : nil
            genres = isEpisode ? [] : Array((summary?.genres ?? program.categories ?? []).prefix(2))
            year = isEpisode ? nil : (summary?.year ?? program.year)
            rating = [summary?.contentRating, program.rating].compactMap { $0 }.first { !$0.isEmpty }
            runtimeMinutes = summary?.runtime
            start = program.startAt
            end = program.endAt
            overview = summary?.overview?.liveTVNonblank
            // Match the web guide. A poster is fitted whole, never cropped
            // to fill a landscape frame. Guide art is the final image source.
            let wide = summary?.backdropUrl.flatMap { $0.isEmpty ? nil : $0 }
            let poster = summary?.posterUrl.flatMap { $0.isEmpty ? nil : $0 }
            posterUrl = wide == nil ? poster : nil
            posterThumbhash = posterUrl == nil ? nil : summary?.posterThumbhash
            backdropUrl = wide ?? program.imageUrl.flatMap { $0.isEmpty ? nil : $0 }
            backdropThumbhash = wide == nil ? nil : summary?.backdropThumbhash
            block = LiveTVGuideBlock(
                channelId: item.channel.id, start: program.startAt, end: program.endAt, program: program
            )
        } else {
            state = .nothingOn
            heading = nil
            episode = nil
            genres = []
            year = nil
            rating = nil
            runtimeMinutes = nil
            start = nil
            end = nil
            overview = nil
            backdropUrl = nil
            backdropThumbhash = nil
            posterUrl = nil
            posterThumbhash = nil
            block = nil
        }
        upNext = isUnlisted ? nil : item.next.map { next in
            UpNext(start: next.program.startAt, title: next.summary?.heading ?? next.program.title)
        }
    }

    /// The card with the guide's own poster, where nothing else is a picture.
    func withPoster(_ url: String?) -> Self {
        guard posterUrl == nil, backdropUrl == nil else { return self }
        var card = self
        card.posterUrl = url?.liveTVNonblank
        return card
    }

    func mark(at now: Date) -> LiveTVMark? { block?.program?.mark(at: now) }

    /// How far through its slot the program is at `now`, 0 to 1; nil once
    /// the slot is over or when nothing is on. A card whose program ended
    /// shows no bar and no time left while the next read is on its way.
    func progress(at now: Date) -> Double? {
        guard let start, let end, end > start, now < end else { return nil }
        return min(1, max(0, now.timeIntervalSince(start) / end.timeIntervalSince(start)))
    }

    /// Whole minutes left at `now`, rounded up; nil when `progress` is.
    func minutesLeft(at now: Date) -> Int? {
        guard progress(at: now) != nil, let end else { return nil }
        return liveTVMinutesLeft(until: end, at: now)
    }
}

/// When On Now is read again by the clock: when the first program that is on
/// a card on screen ends, or the first program a card with nothing on is
/// waiting for starts, and no more often than a floor, so a channel of
/// clips a few seconds long does not read the lineup for every one of them.
enum LiveTVOnNowRefresh {
    /// The shortest time between two reads the clock asks for.
    static let floor: TimeInterval = 20
    /// Cards that name no end (nothing is on anywhere on screen) ask again
    /// this often.
    static let idle: TimeInterval = 5 * 60

    /// The server time of the next read, or nil while no card is on screen.
    static func nextRead(
        items: [LiveTVOnNowItem], visible: Set<String>, lastRead: Date
    ) -> Date? {
        guard !visible.isEmpty else { return nil }
        let earliest = items.lazy
            .filter { visible.contains($0.channel.id) }
            // A card with nothing on changes when what follows starts.
            .compactMap { $0.now?.program.endAt ?? $0.next?.program.startAt }
            .min()
        guard let earliest else { return lastRead.addingTimeInterval(idle) }
        return max(earliest, lastRead.addingTimeInterval(floor))
    }
}

/// Which of the two guide views opens. Remembered on this device, for every
/// profile: it is a habit of the screen, not a setting of the account.
enum LiveTVGuideViewChoice: String, CaseIterable, Sendable {
    case onNow
    case fullGuide

    static let defaultsKey = "liveTV.guideView"

    /// What opens until the viewer picks the other.
    static let initial = Self.fullGuide

    /// The remembered choice.
    static func remembered(in defaults: UserDefaults = .standard) -> LiveTVGuideViewChoice {
        defaults.string(forKey: defaultsKey).flatMap(LiveTVGuideViewChoice.init(rawValue:)) ?? initial
    }

    func remember(in defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// What the guide's program cells are tinted by. The web guide has the same three.
enum LiveTVGuideColor: String, CaseIterable, Identifiable, Sendable {
    case type, channel, none

    var id: Self { self }

    private static func key(_ profile: String) -> String { "liveTV.guideColor.\(profile)" }

    static func remembered(for profile: String, in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: key(profile)).flatMap(Self.init(rawValue:)) ?? .type
    }

    func remember(for profile: String, in defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.key(profile))
    }
}
