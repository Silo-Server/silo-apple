import Foundation

// Wire types for `/api/v2/tv`: scheduled library channels and live streams. Decoded with the app's shared JSON decoder (snake case keys,
// ISO-8601 instants).

/// `GET /api/v2/tv/capabilities`. The one TV route that answers while the
/// feature is turned off.
struct LiveTVCapabilities: Decodable, Equatable, Sendable {
    let revision: String
    let state: String
    /// Per profile. Decoded as optional so an answer without it fails closed.
    let allowed: Bool?
    var supportedModes: [String]? = nil
    var homeRows: Bool? = nil
    /// Whether a heartbeat may carry ``LiveTVStalls``. A server without this
    /// refuses the members, and a refused heartbeat costs the session.
    var liveStallReports: Bool? = nil
    /// Whether a start may declare HEVC and HDR (``LiveTVHEVC``). A server
    /// without this refuses the members.
    var liveHevc: Bool? = nil
    /// Whether a start may ask for the channel's own stream (``LiveTVDirect``).
    /// A server without this refuses the member.
    var liveDirect: Bool? = nil
    /// The administrator's extra buffer for whoever has not chosen one. A
    /// server without this has no such setting.
    var liveBufferDefaultSeconds: Int? = nil
    /// Whether a program read answers with the library's artwork, and takes
    /// the sizes to answer it in.
    var programDetails: Bool? = nil

    /// An entry point shows only when the server has the feature on and the
    /// acting profile may use it.
    var isAvailable: Bool { state == "available" && allowed == true }
}

struct LiveTVChannel: Decodable, Hashable, Identifiable, Sendable {
    let id: String
    /// A display string; two channels can share one, and a channel can have none.
    var number: String? = nil
    let name: String
    var mode: String?
    var logoTone: String?
    /// The group a live channel's source puts it in. Absent on scheduled channels.
    var group: String?
    var isLive: Bool { mode == "live" }
    // Mac only has the scheduled library player.
    var supportsPlayback: Bool {
        #if os(macOS)
        !isLive
        #else
        true
        #endif
    }

    var callsign: String? = nil
    var contentRating: String? = nil
    /// The acting profile's mark.
    var favorite: Bool = false
    /// False when the profile hid every collection that shows the channel and
    /// it is not a favorite. Such a channel still opens and tunes by id.
    var listed: Bool = true
    /// One of a fixed list of color names, drawn from the app's own palette
    /// (``LiveTVChannelColor``). A name the app does not know reads as none.
    var color: String? = nil
    /// The channel's logo: a short-lived URL, read again with the channel
    /// and never stored. A root-relative path (a server that serves its own
    /// artwork) is resolved against the server while decoding.
    @ArtworkURL var logoUrl: String? = nil
    /// How to draw ``onScreenLogoUrl`` over a scheduled channel's picture.
    /// Nil when there is none to draw, or it asks for what this app does not know.
    var onScreenLogo: LiveTVOnScreenLogo?
    @ArtworkURL var onScreenLogoUrl: String? = nil
    /// Why nobody can play the channel now, while the server says so. A
    /// reason this app does not know still means it cannot be played.
    var unplayable: String?
    var isUnplayable: Bool { unplayable != nil }
    /// What a search found it by. Present only on a read with a search.
    var matched: LiveTVSearchMatch?

    enum CodingKeys: String, CodingKey {
        case id, number, name, callsign, contentRating, favorite, listed, color, logoUrl, mode, logoTone, unplayable, matched, group
        case onScreenLogo, onScreenLogoUrl
    }

    init(
        id: String, number: String? = nil, name: String, callsign: String? = nil,
        contentRating: String? = nil, favorite: Bool = false, listed: Bool = true,
        color: String? = nil, logoUrl: String? = nil
    ) {
        self.color = color
        self.logoUrl = logoUrl
        self.id = id
        self.number = number
        self.name = name
        self.callsign = callsign
        self.contentRating = contentRating
        self.favorite = favorite
        self.listed = listed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        number = try container.decodeIfPresent(String.self, forKey: .number)
        name = try container.decode(String.self, forKey: .name)
        mode = try container.decodeIfPresent(String.self, forKey: .mode)
        logoTone = try container.decodeIfPresent(String.self, forKey: .logoTone)
        group = try container.decodeIfPresent(String.self, forKey: .group)
        callsign = try container.decodeIfPresent(String.self, forKey: .callsign)
        contentRating = try container.decodeIfPresent(String.self, forKey: .contentRating)
        favorite = try container.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        listed = try container.decodeIfPresent(Bool.self, forKey: .listed) ?? true
        color = try container.decodeIfPresent(String.self, forKey: .color)
        _logoUrl = try container.decode(ArtworkURL.self, forKey: .logoUrl)
        onScreenLogo = try? container.decodeIfPresent(LiveTVOnScreenLogo.self, forKey: .onScreenLogo)
        _onScreenLogoUrl = try container.decode(ArtworkURL.self, forKey: .onScreenLogoUrl)
        unplayable = try container.decodeIfPresent(String.self, forKey: .unplayable)
        matched = try container.decodeIfPresent(LiveTVSearchMatch.self, forKey: .matched)
    }

    /// The letters a tile shows when the channel has no logo: the first
    /// letter of its first two words, or the first two letters of one word.
    /// The number is not used; it always stands beside the tile.
    var monogram: String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let letters: String
        if words.count >= 2 {
            letters = String(words[0].prefix(1)) + String(words[1].prefix(1))
        } else {
            letters = String(words.first?.prefix(2) ?? "")
        }
        return letters.isEmpty ? (number ?? "") : letters.uppercased()
    }

    /// "8 Series Marathon", or the name alone for a channel with no number.
    var displayName: String {
        guard let number, !number.isEmpty else { return name }
        return "\(number) \(name)"
    }
}

struct LiveTVChannelList: Decodable, Sendable {
    let items: [LiveTVChannel]
    var page: LiveTVPageInfo? = nil
    let lineupRevision: String
}

/// A named group of channels in the administrator's order.
struct LiveTVCollection: Decodable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let channelIds: [String]
    var channelCount: Int? = nil
    /// The profile hid it itself; listed only with `include_hidden=true`.
    let hidden: Bool
}

struct LiveTVCollectionList: Decodable, Sendable {
    let items: [LiveTVCollection]
    let lineupRevision: String
}

/// One scheduled slot. `title` is the movie's or the series' title and
/// `subtitle` an episode's own.
struct LiveTVProgram: Decodable, Hashable, Identifiable, Sendable {
    let id: String
    let channelId: String
    let startAt: Date
    let endAt: Date
    let title: String
    var subtitle: String? = nil
    var seasonNumber: Int? = nil
    var episodeNumber: Int? = nil
    var rating: String? = nil
    var isNew: Bool? = nil
    var isLive: Bool? = nil
    var isPremiere: Bool? = nil
    var year: Int?
    var categories: [String]?
    /// What the program is, as the server names it. Read through ``programKind``.
    var kind: String? = nil
    var description: String?
    @ArtworkURL var imageUrl: String? = nil
    /// The catalog item the slot plays. Carried by a program read, by on-now
    /// and by a guide read that asked for summaries.
    var mediaItemId: String? = nil
    /// `none` for time no guide listing covers. The title is then the channel's name.
    var listing: String? = nil
    var hasListing: Bool { listing != "none" }

    /// At most one, also when the guide says more. A broadcast is live only
    /// while it is on.
    func mark(onNow: Bool) -> LiveTVMark? {
        if onNow, isLive == true { return .live }
        if isPremiere == true { return .premiere }
        return isNew == true ? .new : nil
    }

    func mark(at now: Date) -> LiveTVMark? { mark(onNow: startAt <= now && now < endAt) }

    /// The player says itself whether it is live, which is another thing.
    func playerMark(at now: Date) -> LiveTVMark? {
        let mark = mark(at: now)
        return mark == .live ? nil : mark
    }
}

/// One program read by itself: the slot, and what the lists leave out. Kept
/// apart from ``LiveTVProgram``, which a guide holds thousands of. Every member
/// but the slot can be missing, and an older server sends fewer of them.
struct LiveTVProgramDetails: Decodable, Equatable, Sendable {
    let program: LiveTVProgram
    /// The guide's or the library's score as sent: "7.5/10", or a bare number.
    var starRating: String? = nil
    var credits: [LiveTVCredit] = []
    /// The day an episode first aired, "2008-01-20". Never with ``releaseDate``.
    var airDate: String? = nil
    var releaseDate: String? = nil
    var isRepeat = false
    @ArtworkURL var posterUrl: String? = nil
    /// The library item of a scheduled channel's slot, when the profile may see it.
    var summary: LiveTVProgramSummary? = nil

    enum CodingKeys: String, CodingKey {
        case starRating, credits, airDate, releaseDate, isRepeat, posterUrl, summary
    }

    init(program: LiveTVProgram) { self.program = program }

    init(from decoder: Decoder) throws {
        program = try LiveTVProgram(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        starRating = try container.decodeIfPresent(String.self, forKey: .starRating)
        credits = try container.decodeIfPresent([LiveTVCredit].self, forKey: .credits) ?? []
        airDate = try container.decodeIfPresent(String.self, forKey: .airDate)
        releaseDate = try container.decodeIfPresent(String.self, forKey: .releaseDate)
        isRepeat = try container.decodeIfPresent(Bool.self, forKey: .isRepeat) ?? false
        _posterUrl = try container.decode(ArtworkURL.self, forKey: .posterUrl)
        summary = try container.decodeIfPresent(LiveTVProgramSummary.self, forKey: .summary)
    }
}

/// One person a guide or the library names on a program.
struct LiveTVCredit: Decodable, Hashable, Sendable {
    /// Read through ``LiveTVCreditRole``. One this app does not know is left out.
    let role: String
    let name: String
    /// Who an actor plays.
    var character: String? = nil
}

enum LiveTVCreditRole: String, Sendable {
    case director, actor, writer, adapter, producer, composer, editor, presenter, commentator, guest
}

/// What a program is, for coloring the guide, naming the type and filtering.
/// A kind this app does not know reads as none.
enum LiveTVProgramKind: String, CaseIterable, Identifiable, Sendable {
    case movie, series, sports, news, kids, music, documentary, shopping

    var id: Self { self }
}

extension LiveTVProgram {
    var programKind: LiveTVProgramKind? { kind.flatMap(LiveTVProgramKind.init(rawValue:)) }
}

/// The word beside a program's title.
enum LiveTVMark {
    /// Broadcast as it happens. It says nothing about where the player is.
    case live
    case premiere, new
}

/// What a search found a channel by.
struct LiveTVSearchMatch: Decodable, Hashable, Sendable {
    /// `channel`, `program` (on air) or `upcoming` (within 24 hours).
    let by: String
    var programTitle: String? = nil
    var programStartAt: Date? = nil

    /// The program that starts later, for a channel listed because of it.
    var upcoming: LiveTVOnNowCard.UpNext? {
        guard by == "upcoming", let programTitle, let programStartAt else { return nil }
        return .init(start: programStartAt, title: programTitle)
    }
}

/// What a card or a hero needs of a program's catalog item, read under the
/// acting profile's access. Artwork URLs are short-lived and never stored.
struct LiveTVProgramSummary: Decodable, Hashable, Sendable {
    let mediaItemId: String
    /// `movie` or `episode`.
    var type: String? = nil
    /// The item's own title: the movie's, or the episode's.
    var title: String? = nil
    var seriesTitle: String? = nil
    var seasonNumber: Int? = nil
    var episodeNumber: Int? = nil
    var year: Int? = nil
    /// Minutes. The slot's length is its start and end, not this.
    var runtime: Int? = nil
    var contentRating: String? = nil
    var genres: [String]? = nil
    var overview: String? = nil
    @ArtworkURL var backdropUrl: String? = nil
    var backdropThumbhash: String? = nil
    @ArtworkURL var posterUrl: String? = nil
    var posterThumbhash: String? = nil
    /// The title's clear logo.
    @ArtworkURL var logoUrl: String? = nil

    /// The series' title for an episode, else the item's own.
    var heading: String? {
        if let seriesTitle, !seriesTitle.isEmpty { return seriesTitle }
        return title.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// A program with the summary of the item it plays, when the profile may read it.
struct LiveTVOnNowSlot: Decodable, Hashable, Sendable {
    let program: LiveTVProgram
    var summary: LiveTVProgramSummary? = nil
}

/// One channel of `GET /api/v2/tv/on-now`: what is on air and what follows.
/// A channel with nothing to play has no `now`.
struct LiveTVOnNowItem: Decodable, Hashable, Identifiable, Sendable {
    var channel: LiveTVChannel
    var now: LiveTVOnNowSlot? = nil
    var next: LiveTVOnNowSlot? = nil
    /// When requested, the first of these is also `next`.
    var upcoming: [LiveTVOnNowSlot]? = nil

    var id: String { channel.id }
}

struct LiveTVOnNowPage: Decodable, Sendable {
    var items: [LiveTVOnNowItem]
    var page: LiveTVPageInfo? = nil
    var position: LiveTVListPosition? = nil
    let lineupRevision: String
    /// Names the ordered matches of a search.
    var searchRevision: String? = nil
    /// Every page of one read is for the first page's instant.
    let serverTime: Date
    let timezone: String
    var utcOffsets: [LiveTVUTCOffset]? = nil
    /// The server is still reading what is coming up. The same search finds
    /// more in a few seconds.
    var searchPartial: Bool? = nil
}

struct LiveTVOnNowQuery: Equatable, Sendable {
    var limit: Int
    var channelId: String? = nil
    var upcoming: Int? = nil
    var cursor: String? = nil
    var collectionId: String? = nil
    var listing: LiveTVListing? = nil
    var favoritesOnly = false
    /// The width, in pixels, the card pictures are asked for.
    var backdropWidth: Int? = nil
}

struct LiveTVGuideCell: Decodable, Hashable, Sendable {
    let startAt: Date
    let endAt: Date
    struct Block: Decodable, Hashable, Sendable { let programCount: Int }
    var block: Block? = nil
    /// `program`, `block` or `unavailable`.
    let status: String
    var program: LiveTVProgram? = nil
}

struct LiveTVGuideRow: Decodable, Sendable {
    let channel: LiveTVChannel
    let cells: [LiveTVGuideCell]
}

/// Where a page starts in the list its query names.
struct LiveTVListPosition: Decodable, Sendable {
    let offset: Int
    /// How long the whole list is.
    var total: Int? = nil
}

struct LiveTVPageInfo: Decodable, Sendable {
    var hasMore: Bool = false
    var nextCursor: String? = nil

    enum CodingKeys: String, CodingKey { case hasMore, nextCursor }

    init(hasMore: Bool = false, nextCursor: String? = nil) {
        self.hasMore = hasMore
        self.nextCursor = nextCursor
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
    }
}

/// One page of `GET /api/v2/tv/guide`. `end` is per page: a page cut short in
/// time reports an earlier one than the request asked for.
struct LiveTVGuidePage: Decodable, Sendable {
    let items: [LiveTVGuideRow]
    var page: LiveTVPageInfo? = nil
    let lineupRevision: String
    let start: Date
    let end: Date
    let serverTime: Date
    /// The profile's `tv.timezone` as the server resolved it (`UTC` when unset).
    let timezone: String
    /// What `timezone`'s offset from UTC is over the page's time. Times are
    /// rendered from the zone's name; this is read only when the device does
    /// not know that name.
    var utcOffsets: [LiveTVUTCOffset]? = nil
    /// The summaries of the page's programs, when the read asked for them.
    /// Keyed by each summary's own id: a decoder that rewrites keys cannot
    /// be trusted with ids as dictionary keys.
    var summaries: [String: LiveTVProgramSummary]? = nil
    var position: LiveTVListPosition? = nil
    var searchPartial: Bool? = nil
    /// Names the ordered matches of a search.
    var searchRevision: String? = nil

    enum CodingKeys: String, CodingKey {
        case items, page, position, lineupRevision, start, end, serverTime, timezone, utcOffsets, summaries
        case searchPartial, searchRevision
    }

    init(
        items: [LiveTVGuideRow], page: LiveTVPageInfo? = nil, lineupRevision: String, start: Date, end: Date,
        serverTime: Date, timezone: String, utcOffsets: [LiveTVUTCOffset]? = nil,
        summaries: [String: LiveTVProgramSummary]? = nil, position: LiveTVListPosition? = nil
    ) {
        self.items = items
        self.page = page
        self.lineupRevision = lineupRevision
        self.start = start
        self.end = end
        self.serverTime = serverTime
        self.timezone = timezone
        self.utcOffsets = utcOffsets
        self.summaries = summaries
        self.position = position
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decode([LiveTVGuideRow].self, forKey: .items)
        page = try container.decodeIfPresent(LiveTVPageInfo.self, forKey: .page)
        position = try container.decodeIfPresent(LiveTVListPosition.self, forKey: .position)
        lineupRevision = try container.decode(String.self, forKey: .lineupRevision)
        start = try container.decode(Date.self, forKey: .start)
        end = try container.decode(Date.self, forKey: .end)
        serverTime = try container.decode(Date.self, forKey: .serverTime)
        timezone = try container.decode(String.self, forKey: .timezone)
        utcOffsets = try container.decodeIfPresent([LiveTVUTCOffset].self, forKey: .utcOffsets)
        let raw = try container.decodeIfPresent([String: LiveTVProgramSummary].self, forKey: .summaries)
        searchPartial = try container.decodeIfPresent(Bool.self, forKey: .searchPartial)
        searchRevision = try container.decodeIfPresent(String.self, forKey: .searchRevision)
        summaries = raw.map { Dictionary($0.values.map { ($0.mediaItemId, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
}

struct LiveTVUTCOffset: Decodable, Equatable, Sendable {
    let from: Date
    let utcOffsetSeconds: Int
}

struct LiveTVGuideQuery: Equatable, Sendable {
    var start: Date
    var end: Date
    var limit: Int
    var cursor: String? = nil
    var collectionId: String? = nil
    var listing: LiveTVListing? = nil
    var favoritesOnly = false
    /// Asks for `media_item_id` on each program and the page's summaries.
    var includeSummary = false
    var backdropWidth: Int? = nil
}

/// `POST /api/v2/tv/channels/{id}/tune`: what the acting profile gets on a
/// channel now. It starts nothing.
struct LiveTVTune: Decodable, Sendable {
    /// `on_air` or `unavailable`.
    let status: String
    let serverTime: Date
    let lineupRevision: String
    var fileId: String? = nil
    /// The catalog item `fileId` is a file of.
    var mediaItemId: String? = nil
    var startPositionSeconds: Double? = nil
    var slotEndAt: Date? = nil
    var program: LiveTVProgram? = nil
    var retryAfterSeconds: Int? = nil
}

/// What a TV read or write was refused for, as far as a client acts on it.
enum LiveTVRefusal: Equatable {
    /// `409 capability_disabled`: the feature was turned off.
    case disabled
    /// `404`: outside the profile's lineup, or never existed. Not told apart.
    case notFound
    /// `400 invalid_cursor`: the lineup changed under a guide read.
    case invalidCursor

    init?(_ error: Error) {
        guard case APIv2Error.problem(let problem) = error else { return nil }
        switch problem.identifier {
        case "capability_disabled": self = .disabled
        case "invalid_cursor": self = .invalidCursor
        default:
            guard problem.status == 404 else { return nil }
            self = .notFound
        }
    }
}
