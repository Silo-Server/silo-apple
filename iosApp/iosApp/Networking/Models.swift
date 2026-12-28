import Foundation

// MARK: - Browse / Catalog

struct BrowseItem: Codable, Identifiable, Hashable {
    let contentId: String
    let type: String
    let title: String
    /// Episode context; the server sends it on episode rows (text search
    /// with the `video_with_episodes` or `episode` scope) and on
    /// section-sourced catalog pages (e.g. a Continue Watching shelf paged
    /// through `source=section`), with progress on the latter, and omits it
    /// elsewhere. Defaulted so the memberwise init and synthesized decoder
    /// stay intact.
    var seriesId: String? = nil
    var seriesTitle: String? = nil
    var seasonNumber: Int? = nil
    var episodeNumber: Int? = nil
    var itemSource: String? = nil
    var positionSeconds: Double? = nil
    var durationSeconds: Double? = nil
    var progressUpdatedAt: String? = nil
    /// The series' episode labels: "air_date" when its numbers are synthetic
    /// (see `EpisodeLabel`). Absent from older servers: show the numbers.
    var episodeLabels: String? = nil
    /// An episode's air date, "2026-11-20". Section cards carry it when
    /// `episodeLabels` is "air_date".
    var airDate: String? = nil
    let year: Int?
    let genres: [String]?
    let contentRating: String?
    let advisoryAge: Int?
    let advisorySource: String?
    let status: String?
    let ratingImdb: Double?
    let ratingTmdb: Double?
    let ratingRtCritic: Int?
    let ratingRtAudience: Int?
    let runtime: Int?
    let originalLanguage: String?
    let studios: [String]?
    let networks: [String]?
    let showStatus: String?
    let overview: String?
    var posterIsEpisodeStill: Bool? = nil
    var backdropIsEpisodeStill: Bool? = nil
    @ArtworkURL var posterUrl: String? = nil
    let posterThumbhash: String?
    @ArtworkURL var backdropUrl: String? = nil
    let backdropThumbhash: String?
    /// Episode cards from servers with `episode_parent_artwork`: the series'
    /// and season's own art, never an episode still. Absent otherwise.
    @ArtworkURL var seriesPosterUrl: String? = nil
    var seriesPosterThumbhash: String? = nil
    @ArtworkURL var seriesBackdropUrl: String? = nil
    var seriesBackdropThumbhash: String? = nil
    @ArtworkURL var seasonPosterUrl: String? = nil
    var seasonPosterThumbhash: String? = nil
    let addedAt: String?
    let releaseDate: String?
    let lastAirDate: String?
    let userState: MediaItemUserState?
    let overlaySummary: OverlaySummary?
    /// Set on a box set search result lifted into a card
    /// (`BrowseItem(boxSet:)`): the box set the card stands for. Absent on
    /// every catalog card.
    var boxSet: CatalogBoxSet? = nil
    /// On an audiobook or ebook that is an edition: its book, unless a
    /// `workTitle` comes with it. Read it through ``TitleIdentity``, which
    /// also says which ID a request names.
    var workId: String? = nil
    var workTitle: String? = nil
    /// On a book: the edition its Play button opens, and what that is.
    var playContentId: String? = nil
    var book: BookCard? = nil
    /// Up to three names in credit order, on books in catalog lists.
    var authors: [String]? = nil
    var id: String { contentId }
}

/// Tech-level overlay data derived server-side from the best-ranked file's
/// media metadata. Mirrors `internal/overlays/summary.go` →
/// `OverlaySummary` on the Go side. Ratings, metadata, and ribbon overlays
/// pull their values from item-level fields (ratingImdb, year, …), not this
/// struct.
struct OverlaySummary: Codable, Hashable {
    let resolution: String?
    let hdr: String?
    let audio: String?
    let audioChannels: String?
    let videoCodec: String?
    let container: String?
    let aspectRatio: String?
    let releaseType: String?
    let edition: String?
    let multiAudio: Bool?
    let multiSub: Bool?
}

struct MediaItemUserState: Codable, Hashable {
    let played: Bool
    let isFavorite: Bool
    let inWatchlist: Bool
    /// The profile marked the movie or series Not interested. Nil when the
    /// server predates the mark, which then can't be offered.
    var notInterested: Bool? = nil
    /// Episodes the profile has watched, and available episodes it has not.
    /// The v2 catalog sends them only for a series or season the profile has
    /// not finished.
    var watchedCount: Int? = nil
    var unplayedCount: Int? = nil

    init(
        played: Bool = false,
        isFavorite: Bool = false,
        inWatchlist: Bool = false,
        notInterested: Bool? = nil,
        watchedCount: Int? = nil,
        unplayedCount: Int? = nil
    ) {
        self.played = played
        self.isFavorite = isFavorite
        self.inWatchlist = inWatchlist
        self.notInterested = notInterested
        self.watchedCount = watchedCount
        self.unplayedCount = unplayedCount
    }

    /// The episodes a started, unfinished series or season has left, or nil.
    /// An untouched one has none to show: its count would be on every new
    /// show. Mirrors `remainingEpisodes` in web's `CardWatchStatus.tsx`.
    var episodesLeft: Int? {
        guard !played, (watchedCount ?? 0) > 0, let unplayedCount, unplayedCount > 0 else { return nil }
        return unplayedCount
    }
}

struct CatalogResponse: Codable {
    /// Nil when it can't be exact because the server counts books that this
    /// app leaves out.
    private(set) var total: Int?
    private(set) var totalExact: Bool?
    /// The exact size the server gave, with the books this app leaves out. It
    /// tells whether a list changed, and is not a number to show.
    private(set) var listSize: Int?
    let hasMore: Bool?
    /// Without the books the apps can't open: a list can mix in books that
    /// are only ebooks.
    private(set) var items: [BrowseItem]
    /// Whether the list has left out such a book, here or on an earlier page.
    private(set) var leavesOutBooks: Bool

    init(items: [BrowseItem], total: Int?, totalExact: Bool?, hasMore: Bool?) {
        let shown = items.filter(\.identity.isOpenable)
        self.items = shown
        self.total = total
        self.totalExact = totalExact
        self.listSize = totalExact == false ? nil : total
        self.hasMore = hasMore
        self.leavesOutBooks = false
        guard shown.count < items.count else { return }
        leaveOutBooks()
        // The whole list is here, so what is left of it can be counted.
        if hasMore == false, total == items.count {
            self.total = shown.count
            self.totalExact = totalExact
        }
    }

    /// Takes note that the list has books the app leaves out, which `total`
    /// counts.
    mutating func leaveOutBooks() {
        leavesOutBooks = true
        dropTotal()
    }

    /// Adds what the pages read before this one show.
    mutating func prepend(_ earlier: [BrowseItem]) {
        items = earlier + items
    }

    /// For a list that may still turn out to have such books.
    mutating func dropTotal() {
        total = nil
        totalExact = false
    }

    /// One v2 catalog page as the card grids show it.
    init(catalogPage page: APIv2CatalogPage) {
        self.init(items: page.items, total: page.total, totalExact: page.totalExact, hasMore: page.page.hasMore)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            items: try c.decodeIfPresent([BrowseItem].self, forKey: .items) ?? [],
            total: try c.decodeIfPresent(Int.self, forKey: .total),
            totalExact: try c.decodeIfPresent(Bool.self, forKey: .totalExact),
            hasMore: try c.decodeIfPresent(Bool.self, forKey: .hasMore)
        )
        // A cached response holds only the items it shows.
        if try c.decodeIfPresent(Bool.self, forKey: .leavesOutBooks) == true { leavesOutBooks = true }
        if let size = try c.decodeIfPresent(Int.self, forKey: .listSize) { listSize = size }
    }
}

// MARK: - Home Sections

struct SectionItem: Codable, Identifiable, Hashable {
    let contentId: String
    let type: String
    let title: String
    let seriesId: String?
    let seriesTitle: String?
    let seasonNumber: Int?
    let episodeNumber: Int?
    let year: Int?
    let genres: [String]?
    let status: String?
    let ratingImdb: Double?
    let ratingTmdb: Double?
    let ratingRtCritic: Int?
    let ratingRtAudience: Int?
    let contentRating: String?
    let advisoryAge: Int?
    let advisorySource: String?
    let runtime: Int?
    let originalLanguage: String?
    let studios: [String]?
    let networks: [String]?
    let showStatus: String?
    let overview: String?
    let itemSource: String?
    let positionSeconds: Double?
    let durationSeconds: Double?
    let progressUpdatedAt: String?
    /// The series' episode labels: "air_date" when its numbers are synthetic
    /// (see `EpisodeLabel`). Absent from older servers: show the numbers.
    var episodeLabels: String? = nil
    /// An episode's air date, "2026-11-20". Section cards carry it when
    /// `episodeLabels` is "air_date".
    var airDate: String? = nil
    var posterIsEpisodeStill: Bool? = nil
    var backdropIsEpisodeStill: Bool? = nil
    @ArtworkURL var posterUrl: String? = nil
    let posterThumbhash: String?
    @ArtworkURL var backdropUrl: String? = nil
    let backdropThumbhash: String?
    /// Episode cards from servers with `episode_parent_artwork`: the series'
    /// and season's own art, never an episode still. Absent otherwise.
    @ArtworkURL var seriesPosterUrl: String? = nil
    var seriesPosterThumbhash: String? = nil
    @ArtworkURL var seriesBackdropUrl: String? = nil
    var seriesBackdropThumbhash: String? = nil
    @ArtworkURL var seasonPosterUrl: String? = nil
    var seasonPosterThumbhash: String? = nil
    @ArtworkURL var logoUrl: String? = nil
    let userState: MediaItemUserState?
    let overlaySummary: OverlaySummary?
    /// This profile's metadata language when the card's description is not
    /// in it yet. Drives the hero's on-view translation.
    var pendingTranslationLanguage: String? = nil
    /// Localized fields ("overview", "tagline") machine-translated by AI.
    var machineTranslatedFields: [String]? = nil
    /// A series' last air date, "2023-05-28". Absent from older servers and caches.
    var lastAirDate: String? = nil
    /// On an audiobook or ebook that is an edition: its book, unless a
    /// `workTitle` comes with it. Read it through ``TitleIdentity``, which
    /// also says which ID a request names.
    var workId: String? = nil
    var workTitle: String? = nil
    /// On a book: the edition its Play button opens, and what that is.
    var playContentId: String? = nil
    var book: BookCard? = nil
    /// Up to three names in credit order, on books in catalog lists.
    var authors: [String]? = nil
    var id: String { contentId }

    /// Lift a catalog row into a section row so client-composed shelves
    /// (Watch Party's picker) render through the same `SectionRow` as Home.
    init(browseItem item: BrowseItem, positionSeconds: Double? = nil, durationSeconds: Double? = nil) {
        contentId = item.contentId
        type = item.type
        title = item.title
        seriesId = item.seriesId
        seriesTitle = item.seriesTitle
        seasonNumber = item.seasonNumber
        episodeNumber = item.episodeNumber
        year = item.year
        genres = item.genres
        status = item.status
        ratingImdb = item.ratingImdb
        ratingTmdb = item.ratingTmdb
        ratingRtCritic = item.ratingRtCritic
        ratingRtAudience = item.ratingRtAudience
        contentRating = item.contentRating
        advisoryAge = item.advisoryAge
        advisorySource = item.advisorySource
        runtime = item.runtime
        originalLanguage = item.originalLanguage
        studios = item.studios
        networks = item.networks
        showStatus = item.showStatus
        overview = item.overview
        itemSource = item.itemSource
        self.positionSeconds = positionSeconds ?? item.positionSeconds
        self.durationSeconds = durationSeconds ?? item.durationSeconds
        progressUpdatedAt = item.progressUpdatedAt
        episodeLabels = item.episodeLabels
        airDate = item.airDate
        posterIsEpisodeStill = item.posterIsEpisodeStill
        backdropIsEpisodeStill = item.backdropIsEpisodeStill
        posterUrl = item.posterUrl
        posterThumbhash = item.posterThumbhash
        backdropUrl = item.backdropUrl
        backdropThumbhash = item.backdropThumbhash
        seriesPosterUrl = item.seriesPosterUrl
        seriesPosterThumbhash = item.seriesPosterThumbhash
        seriesBackdropUrl = item.seriesBackdropUrl
        seriesBackdropThumbhash = item.seriesBackdropThumbhash
        seasonPosterUrl = item.seasonPosterUrl
        seasonPosterThumbhash = item.seasonPosterThumbhash
        logoUrl = nil
        userState = item.userState
        overlaySummary = item.overlaySummary
        lastAirDate = item.lastAirDate
        workId = item.workId
        workTitle = item.workTitle
        playContentId = item.playContentId
        book = item.book
        authors = item.authors
    }
}

enum SiloMediaType {
    private static func normalized(_ type: String) -> String {
        type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static let movies: Set<String> = ["movie", "movies", "film"]
    private static let series: Set<String> = ["series", "show", "shows", "tv", "tvshows"]
    private static let episodes: Set<String> = ["episode", "episodes"]
    private static let audiobooks: Set<String> = ["audiobook", "audiobooks"]
    private static let ebooks: Set<String> = ["ebook", "ebooks"]
    private static let videos = movies.union(episodes)
    private static let libraryTypes = movies.union(series).union(audiobooks).union(["mixed", "books"])

    /// An audiobook: an edition of a book, with its files and progress. A
    /// book is not one; see ``isBook(_:)``.
    static func isAudiobook(_ type: String) -> Bool {
        audiobooks.contains(normalized(type))
    }

    static func isEbook(_ type: String) -> Bool {
        ebooks.contains(normalized(type))
    }

    /// A book: one title with its audiobooks and ebooks as editions. It has
    /// no file, so its ID never goes to a player.
    static func isBook(_ type: String) -> Bool {
        normalized(type) == "book"
    }

    /// What opens the book page and draws a book's cover.
    static func isBookOrAudiobook(_ type: String) -> Bool {
        isBook(type) || isAudiobook(type)
    }

    static func isSeries(_ type: String) -> Bool {
        series.contains(normalized(type))
    }

    static func isMovieLibrary(_ type: String) -> Bool {
        movies.contains(normalized(type))
    }

    static func isEpisode(_ type: String) -> Bool {
        episodes.contains(normalized(type))
    }

    /// A local trailer, featurette or other extra of a movie or series.
    static func isExtra(_ type: String) -> Bool {
        normalized(type) == "extra"
    }

    /// A movie or episode, which the video player takes by its own ID.
    static func isVideo(_ type: String) -> Bool {
        videos.contains(normalized(type))
    }

    /// A library of audiobooks, ebooks or both; `Library.bookFormats` says
    /// which.
    static func isBooksLibrary(_ type: String) -> Bool {
        normalized(type) == "books"
    }

    /// A mixed library holds movies and series, each with its own concrete type.
    static func isMixedLibrary(_ type: String) -> Bool {
        normalized(type) == "mixed"
    }

    static func isSupportedLibrary(_ type: String) -> Bool {
        libraryTypes.contains(normalized(type))
    }
}

extension BrowseItem {
    /// A book, or an audiobook edition of one.
    var isBookOrAudiobook: Bool { SiloMediaType.isBookOrAudiobook(type) }

    /// Lift a Home row into the catalog shape for Watch Party's picker, which
    /// opens a confirmation page from a `BrowseItem`. Every field the two
    /// types share is copied; artwork on a decoded section row is already
    /// resolved. `addedAt` and `releaseDate` are not on section rows and
    /// stay nil.
    init(sectionItem item: SectionItem) {
        self.init(
            contentId: item.contentId,
            type: item.type,
            title: item.title,
            seriesId: item.seriesId,
            seriesTitle: item.seriesTitle,
            seasonNumber: item.seasonNumber,
            episodeNumber: item.episodeNumber,
            itemSource: item.itemSource,
            positionSeconds: item.positionSeconds,
            durationSeconds: item.durationSeconds,
            progressUpdatedAt: item.progressUpdatedAt,
            episodeLabels: item.episodeLabels,
            airDate: item.airDate,
            year: item.year,
            genres: item.genres,
            contentRating: item.contentRating,
            advisoryAge: item.advisoryAge,
            advisorySource: item.advisorySource,
            status: item.status,
            ratingImdb: item.ratingImdb,
            ratingTmdb: item.ratingTmdb,
            ratingRtCritic: item.ratingRtCritic,
            ratingRtAudience: item.ratingRtAudience,
            runtime: item.runtime,
            originalLanguage: item.originalLanguage,
            studios: item.studios,
            networks: item.networks,
            showStatus: item.showStatus,
            overview: item.overview,
            posterIsEpisodeStill: item.posterIsEpisodeStill,
            backdropIsEpisodeStill: item.backdropIsEpisodeStill,
            posterUrl: item.posterUrl,
            posterThumbhash: item.posterThumbhash,
            backdropUrl: item.backdropUrl,
            backdropThumbhash: item.backdropThumbhash,
            seriesPosterUrl: item.seriesPosterUrl,
            seriesPosterThumbhash: item.seriesPosterThumbhash,
            seriesBackdropUrl: item.seriesBackdropUrl,
            seriesBackdropThumbhash: item.seriesBackdropThumbhash,
            seasonPosterUrl: item.seasonPosterUrl,
            seasonPosterThumbhash: item.seasonPosterThumbhash,
            addedAt: nil,
            releaseDate: nil,
            lastAirDate: item.lastAirDate,
            userState: item.userState,
            overlaySummary: item.overlaySummary,
            workId: item.workId,
            workTitle: item.workTitle,
            playContentId: item.playContentId,
            book: item.book,
            authors: item.authors
        )
    }
}

extension SectionItem {
    /// A book, or an audiobook edition of one.
    var isBookOrAudiobook: Bool { SiloMediaType.isBookOrAudiobook(type) }

    /// Home includes rows from unsupported libraries, so filter each item.
    /// Books without an audiobook stay out: no app reads ebooks.
    var isSupportedInSections: Bool {
        switch identity.playback {
        case .video, .audiobook: true
        case .none: SiloMediaType.isSeries(type) || SiloMediaType.isBook(type) && identity.isOpenable
        }
    }
}

/// Series and season art an episode card carries next to its own, from servers
/// that advertise `episode_parent_artwork`. None of it is an episode still, so
/// spoiler protection never hides it.
protocol EpisodeParentArtwork {
    var type: String { get }
    var seriesPosterUrl: String? { get }
    var seriesPosterThumbhash: String? { get }
    var seriesBackdropUrl: String? { get }
    var seriesBackdropThumbhash: String? { get }
    var seasonPosterUrl: String? { get }
    var seasonPosterThumbhash: String? { get }
}

extension EpisodeParentArtwork {
    /// The series backdrop a hero draws for an episode in place of the
    /// episode's own `backdrop_url`, which is usually a small still. Nil for
    /// other types and on older servers, which keep the existing behavior.
    var episodeSeriesBackdrop: (url: String, thumbhash: String?)? {
        guard SiloMediaType.isEpisode(type),
              let url = seriesBackdropUrl, !url.isEmpty else { return nil }
        return (url, seriesBackdropThumbhash)
    }

    /// Portrait art for an episode: its season's poster, else its series'.
    var episodeShowPoster: (url: String, thumbhash: String?)? {
        guard SiloMediaType.isEpisode(type) else { return nil }
        if let url = seasonPosterUrl, !url.isEmpty { return (url, seasonPosterThumbhash) }
        if let url = seriesPosterUrl, !url.isEmpty { return (url, seriesPosterThumbhash) }
        return nil
    }
}

extension SectionItem: EpisodeParentArtwork {}
extension BrowseItem: EpisodeParentArtwork {}
extension ItemDetail: EpisodeParentArtwork {}
extension APIv2CatalogRead.CatalogItemDetail: EpisodeParentArtwork {}

/// One card of a row of collections (`section_type` `collection_posters`):
/// a collection the viewer can see, which the card opens.
struct SectionCollectionCard: Codable, Hashable, Identifiable {
    /// Whose collection the card is, with what opening it needs.
    enum Source: Hashable {
        /// A server collection, opened in a library the viewer can open
        /// that holds it.
        case library(libraryId: Int)
        /// A personal collection and the profile that made it.
        case user(creatorProfileId: String?)
    }

    let id: String
    let source: Source
    let title: String
    /// The assigned poster, else the viewer's collage of the collection's
    /// titles. Nil when the collection has neither: the card shows the
    /// collection placeholder.
    @ArtworkURL var posterUrl: String?
    let posterThumbhash: String?
    /// A server collection's wide backdrop, at the size its page draws it,
    /// for the hero while the card is focused. Nil when it has none, always
    /// for a personal collection, and from a server that predates it.
    @ArtworkURL var backdropUrl: String?
    let backdropThumbhash: String?
    /// The titles the viewer sees in the collection.
    let itemCount: Int

    /// Unique within a row: a server and a personal collection could share
    /// an id.
    var rowKey: String {
        switch source {
        case .library: "library:\(id)"
        case .user: "user:\(id)"
        }
    }

    var isPersonal: Bool {
        if case .user = source { return true }
        return false
    }

    /// The profile that made a personal collection.
    var creatorProfileId: String? {
        if case .user(let creatorProfileId) = source { return creatorProfileId }
        return nil
    }

    init(
        id: String,
        source: Source,
        title: String,
        posterUrl: String? = nil,
        posterThumbhash: String? = nil,
        backdropUrl: String? = nil,
        backdropThumbhash: String? = nil,
        itemCount: Int
    ) {
        self.id = id
        self.source = source
        self.title = title
        self.posterUrl = posterUrl
        self.posterThumbhash = posterThumbhash
        self.backdropUrl = backdropUrl
        self.backdropThumbhash = backdropThumbhash
        self.itemCount = itemCount
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, title, posterUrl, posterThumbhash, backdropUrl, backdropThumbhash
        case itemCount, libraryId, creatorProfileId
    }

    /// Throws for an unknown source and for a server collection without a
    /// library, which no page could open.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        posterUrl = try c.decode(ArtworkURL.self, forKey: .posterUrl).wrappedValue.flatMap { $0.isEmpty ? nil : $0 }
        posterThumbhash = try c.decodeIfPresent(String.self, forKey: .posterThumbhash).flatMap { $0.isEmpty ? nil : $0 }
        // Optional extras: a malformed backdrop leaves the card without one
        // rather than dropping the card.
        backdropUrl = (try? c.decode(ArtworkURL.self, forKey: .backdropUrl))?.wrappedValue.flatMap { $0.isEmpty ? nil : $0 }
        backdropThumbhash = ((try? c.decodeIfPresent(String.self, forKey: .backdropThumbhash)) ?? nil)
            .flatMap { $0.isEmpty ? nil : $0 }
        itemCount = try c.decodeIfPresent(Int.self, forKey: .itemCount) ?? 0
        switch try c.decode(String.self, forKey: .source) {
        case "library":
            // The API sends the library id as a string; a cached card holds an Int.
            var libraryId = (try? c.decodeIfPresent(Int.self, forKey: .libraryId)) ?? nil
            if libraryId == nil {
                libraryId = try c.decodeIfPresent(String.self, forKey: .libraryId).flatMap { Int($0) }
            }
            guard let libraryId else {
                throw DecodingError.dataCorruptedError(
                    forKey: .libraryId, in: c, debugDescription: "A server collection card needs library_id"
                )
            }
            source = .library(libraryId: libraryId)
        case "user":
            let creator = try c.decodeIfPresent(String.self, forKey: .creatorProfileId)
            source = .user(creatorProfileId: creator.flatMap { $0.isEmpty ? nil : $0 })
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .source, in: c, debugDescription: "Unknown collection card source \(other)"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(posterUrl, forKey: .posterUrl)
        try c.encodeIfPresent(posterThumbhash, forKey: .posterThumbhash)
        try c.encodeIfPresent(backdropUrl, forKey: .backdropUrl)
        try c.encodeIfPresent(backdropThumbhash, forKey: .backdropThumbhash)
        try c.encode(itemCount, forKey: .itemCount)
        switch source {
        case .library(let libraryId):
            try c.encode("library", forKey: .source)
            try c.encode(libraryId, forKey: .libraryId)
        case .user(let creatorProfileId):
            try c.encode("user", forKey: .source)
            try c.encodeIfPresent(creatorProfileId, forKey: .creatorProfileId)
        }
    }

    /// The card as the collection poster cards draw it.
    var libraryCollection: LibraryCollection {
        LibraryCollection(
            id: id,
            name: title,
            itemCount: itemCount,
            posterUrl: posterUrl,
            posterThumbhash: posterThumbhash,
            kind: isPersonal ? .userCollections : .regular,
            creatorProfileId: creatorProfileId
        )
    }

    /// The collection's page, opened as the Collections tab opens a server
    /// collection, keeping the library page's Movies or Shows filter, and as
    /// the personal collections list opens one of its own.
    func route(mediaScope: LibraryMediaScope? = nil) -> Route {
        switch source {
        case .library(let libraryId):
            .libraryCollection(libraryId: libraryId, collectionId: id, title: title, kind: .regular, mediaScope: mediaScope)
        case .user:
            .collectionDetail(collectionId: id, title: title)
        }
    }
}

/// Decodes one element of a list, keeping nil for an element that fails, so
/// one bad card leaves the rest of its row.
struct LossyElement<Element: Decodable>: Decodable {
    let value: Element?

    init(from decoder: Decoder) throws {
        value = try? Element(from: decoder)
    }
}

struct ResolvedSection: Codable, Identifiable {
    /// A row whose cards are collections rather than titles.
    static let collectionPostersType = "collection_posters"
    /// A row of one collection's titles.
    static let collectionType = "collection"

    let id: String
    let sectionType: String
    let title: String
    let featured: Bool?
    let itemLimit: Int?
    let totalCount: Int?
    let isCustom: Bool?
    let customized: Bool?
    let items: [SectionItem]
    /// The catalog key of the server's own title (`home.section.*`), sent
    /// only while the title is the server's text, never an admin's rename.
    let titleKey: String?
    /// The values that key's placeholder takes (`{"library": "Movies"}`).
    let titleArgs: [String: String]?
    /// A row of collections' cards, in the row's order. Such a row has no
    /// `items`; every other row has no collections.
    let collections: [SectionCollectionCard]
    /// The one library the row's filter names, when the viewer can open it.
    /// Its cards open in that library, as a library page's do, so
    /// `catalog.scope_versions_to_library` applies to them.
    let libraryId: Int?

    /// Whether this row's cards are collections. Rows like this have no
    /// titles, so they have no full page, are never the hero, and are left
    /// out of passes over titles.
    var holdsCollections: Bool {
        sectionType == Self.collectionPostersType || !collections.isEmpty
    }

    /// Whether the row has anything to show. Every page leaves out a row
    /// without cards.
    var hasCards: Bool {
        holdsCollections ? !collections.isEmpty : !items.isEmpty
    }

    /// Whether this section is featured (defaults to false if nil). A row of
    /// collections has no title to feature, so it never is.
    var isFeatured: Bool { (featured ?? false) && !holdsCollections }

    /// The section with `items` in place of its own.
    func replacingItems(_ items: [SectionItem]) -> ResolvedSection {
        ResolvedSection(
            id: id,
            sectionType: sectionType,
            title: title,
            featured: featured,
            itemLimit: itemLimit,
            totalCount: totalCount,
            isCustom: isCustom,
            customized: customized,
            items: items,
            titleKey: titleKey,
            titleArgs: titleArgs,
            collections: collections,
            libraryId: libraryId
        )
    }

    /// The title in the language `locale` shows: the catalog's translation of
    /// the server's own title, else `title` as sent.
    func displayTitle(in locale: Locale) -> String {
        displayTitle(language: AppLanguage.language(of: locale))
    }

    func displayTitle(language: String) -> String {
        AppLanguage.serverText(title, key: titleKey, args: titleArgs, language: language)
    }

    init(
        id: String,
        sectionType: String,
        title: String,
        featured: Bool?,
        itemLimit: Int?,
        totalCount: Int?,
        isCustom: Bool?,
        customized: Bool?,
        items: [SectionItem],
        titleKey: String? = nil,
        titleArgs: [String: String]? = nil,
        collections: [SectionCollectionCard] = [],
        libraryId: Int? = nil
    ) {
        self.id = id
        self.sectionType = sectionType
        self.title = title
        self.featured = featured
        self.itemLimit = itemLimit
        self.totalCount = totalCount
        self.isCustom = isCustom
        self.customized = customized
        self.items = items
        self.titleKey = titleKey
        self.titleArgs = titleArgs
        self.collections = collections
        self.libraryId = libraryId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        sectionType = try c.decode(String.self, forKey: .sectionType)
        title = try c.decode(String.self, forKey: .title)
        featured = try c.decodeIfPresent(Bool.self, forKey: .featured)
        itemLimit = try c.decodeIfPresent(Int.self, forKey: .itemLimit)
        totalCount = try c.decodeIfPresent(Int.self, forKey: .totalCount)
        isCustom = try c.decodeIfPresent(Bool.self, forKey: .isCustom)
        customized = try c.decodeIfPresent(Bool.self, forKey: .customized)
        items = try c.decodeIfPresent([SectionItem].self, forKey: .items) ?? []
        // Optional extras: a malformed key or argument map shows `title`
        // rather than failing the row.
        titleKey = (try? c.decodeIfPresent(String.self, forKey: .titleKey)) ?? nil
        titleArgs = (try? c.decodeIfPresent([String: String].self, forKey: .titleArgs)) ?? nil
        // A card that fails to decode is left out, as the server leaves out
        // collections the viewer can't see; the row keeps the others.
        collections = ((try? c.decodeIfPresent([LossyElement<SectionCollectionCard>].self, forKey: .collections)) ?? nil)?
            .compactMap(\.value) ?? []
        // The API sends the id as a string; a cached row holds an Int. A
        // malformed one opens the row's cards without a library.
        let rawLibraryId = (try? c.decode(Int.self, forKey: .libraryId))
            ?? (try? c.decode(String.self, forKey: .libraryId)).flatMap { Int($0) }
        libraryId = rawLibraryId.flatMap { $0 > 0 ? $0 : nil }
    }
}

struct SectionsResponse: Codable {
    let sections: [ResolvedSection]

    init(sections: [ResolvedSection]) {
        self.sections = Self.strippingUnsupportedItems(sections)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decoded = try c.decodeIfPresent([ResolvedSection].self, forKey: .sections) ?? []
        sections = Self.strippingUnsupportedItems(decoded)
    }

    /// Mirror of `LibrariesResponse` gating: unsupported library types are
    /// hidden from the library list, so their items must not surface through
    /// server-built sections either. Sections emptied by the strip are kept —
    /// every consumer already drops empty sections before rendering.
    private static func strippingUnsupportedItems(
        _ sections: [ResolvedSection]
    ) -> [ResolvedSection] {
        sections.map { section in
            let kept = section.items.filter(\.isSupportedInSections)
            guard kept.count != section.items.count else { return section }
            return section.replacingItems(kept)
        }
    }
}

// MARK: - Item Detail

struct ItemDetail: Codable {
    let contentId: String
    let type: String
    let status: String?
    let title: String
    let sortTitle: String?
    let originalTitle: String?
    let originalLanguage: String?
    let showStatus: String?
    let year: Int?
    let overview: String?
    let tagline: String?
    let runtime: Int?
    let contentRating: String?
    let advisoryAge: Int?
    let advisorySource: String?
    let genres: [String]?
    let ratingImdb: Double?
    let ratingTmdb: Double?
    let ratingRtCritic: Int?
    let ratingRtAudience: Int?
    /// The ratings row the server chose for this title, in display order.
    /// Nil from a server that predates it; read `displayRatings`, which
    /// falls back to IMDb and TMDB, rather than this directly.
    var ratings: [DisplayRating]? = nil
    let imdbId: String?
    let tmdbId: String?
    let tvdbId: String?
    let cast: [CastMember]?
    let crew: [CrewMember]?
    let studios: [String]?
    let networks: [String]?
    let countries: [String]?
    let releaseDate: String?
    let firstAirDate: String?
    let lastAirDate: String?
    var posterIsEpisodeStill: Bool? = nil
    var backdropIsEpisodeStill: Bool? = nil
    @ArtworkURL var posterUrl: String? = nil
    let posterThumbhash: String?
    @ArtworkURL var backdropUrl: String? = nil
    let backdropThumbhash: String?
    /// Episode cards from servers with `episode_parent_artwork`: the series'
    /// and season's own art, never an episode still. Absent otherwise.
    @ArtworkURL var seriesPosterUrl: String? = nil
    var seriesPosterThumbhash: String? = nil
    @ArtworkURL var seriesBackdropUrl: String? = nil
    var seriesBackdropThumbhash: String? = nil
    @ArtworkURL var seasonPosterUrl: String? = nil
    var seasonPosterThumbhash: String? = nil
    @ArtworkURL var logoUrl: String? = nil
    let seasonCount: Int?
    let seriesId: String?
    let seriesTitle: String?
    let seasonNumber: Int?
    let episodeNumber: Int?
    let episodeCount: Int?
    let airDate: String?
    /// Series broadcast time and IANA timezone from v2 detail reads.
    var airTime: String? = nil
    var airTimezone: String? = nil
    /// Local folder paths on the server for a series (curators/admins).
    var folderPaths: [String]? = nil
    /// `MetadataField` enum values locked against automatic provider refreshes.
    var lockedFields: [Int]? = nil
    /// The series' episode labels, on a series, season or episode detail:
    /// "air_date" when its numbers are synthetic (see `EpisodeLabel`).
    var episodeLabels: String? = nil
    let isSpecials: Bool?
    let userData: LeafItemUserData?
    let versions: [FileVersion]?
    var playbackVariants: [PlaybackVariant]? = nil
    let subtitles: [SubtitleInfoBasic]?
    let intro: TimeRange?
    let credits: TimeRange?
    /// Server-resolved subtitle policy, folded in from the watch detail
    /// during playback enrichment (absent on the raw catalog payload).
    /// The signature is only present when an explicit per-series /
    /// per-movie subtitle override is stored, so it doubles as the
    /// "user picked a track" marker for selector seeding. The language comes
    /// only from the watch detail, which also sets the flag.
    var effectiveSubtitleLanguage: String? = nil
    /// Optional so payloads cached or written without it still decode.
    var hasWatchDetailSubtitlePolicy: Bool? = nil
    let effectiveSubtitleMode: String?
    let effectiveShowForcedSubtitles: Bool?
    let effectiveSubtitleTrackSignature: SubtitleTrackSignature?
    let overlaySummary: OverlaySummary?
    let audiobook: AudiobookDetail?
    /// Set by the server (omitted when empty) when a description exists
    /// but is not yet available in the viewer's resolved metadata
    /// language. Drives the on-view "translate this description"
    /// affordance; clears once the localized overview lands.
    let pendingTranslationLanguage: String?
    /// Remote provider videos (YouTube trailers, teasers, …) for movies and
    /// series, pre-ordered by the server (trailers first, official first).
    /// Never populated for episodes.
    ///
    /// `var` with a default (rather than `let`) purely so the synthesized
    /// memberwise initializer keeps a default for this parameter: the
    /// detail views rebuild an `ItemDetail` field-by-field when folding in
    /// watch metadata, and those call sites must keep compiling. Optional
    /// `var`s are still decoded normally (unlike `let`s with an initial
    /// value, which Codable skips).
    var videos: [ItemVideo]? = nil
    /// Local extras discovered by the scanner. Each carries its own
    /// `contentId`, playable through the normal `/watch` flow.
    var extras: [ItemExtra]? = nil
    /// The viewer's favorite, watchlist and played flags from the v2 detail
    /// read (`user_state`); absent without a profile. `var` with a default
    /// for the same memberwise-initializer reason as `videos`.
    var userState: MediaItemUserState? = nil
    /// Localized fields ("overview", "tagline") whose text was machine
    /// translated by AI. `var` with a default for the same memberwise-
    /// initializer reason as `videos`.
    var machineTranslatedFields: [String]? = nil
    /// Local theme audio for this page, resolved by the server: a season
    /// without themes carries its series' set, an episode its season's, then
    /// its series'. `var` with a default for the same memberwise-initializer
    /// reason as `videos`.
    var themes: ThemeSongSet? = nil
    /// The viewer's own rating from the v2 detail read (`user_rating`), 1 to
    /// 10 where 7 is 3.5 stars; nil when unrated or without a profile. The
    /// server's value at fetch time: a title page shows
    /// `ItemDetailViewModel.userRating`, which also carries unconfirmed
    /// edits. `var` with a default for the same memberwise-initializer reason
    /// as `videos`.
    var userRating: Int? = nil
    /// On an audiobook or ebook that is an edition: its book.
    var workId: String? = nil
    /// On a book: the edition its main button opens.
    var playContentId: String? = nil
    /// On a book: its people, rows and editions.
    var book: BookDetail? = nil
}

extension ItemDetail {
    /// An audiobook edition, with its files and progress. A book is not one;
    /// `audiobookPage(of:)` gives the page of one of its editions.
    var isAudiobook: Bool {
        audiobook != nil || SiloMediaType.isAudiobook(type)
    }

    /// A book, or one of its editions: what the book page takes.
    var isBookPage: Bool { isAudiobook || SiloMediaType.isBook(type) || SiloMediaType.isEbook(type) }

    var bookSeriesName: String? { (book?.series ?? audiobook?.series)?.name }

    /// See `WatchDetail.showsForcedSubtitles`: a missing value is the
    /// contract default, which is on.
    var showsForcedSubtitles: Bool { effectiveShowForcedSubtitles ?? true }
}

/// A remote provider video reference (server `ItemVideoInfo`). The site
/// reference (`site` + `siteKey`) is all a client needs to build thumbnail,
/// watch, and embed URLs — see ``TrailerRail``.
struct ItemVideo: Codable, Hashable {
    let kind: String
    let site: String
    let siteKey: String
    let name: String?
    let language: String?
    let isOfficial: Bool

    init(
        kind: String,
        site: String,
        siteKey: String,
        name: String? = nil,
        language: String? = nil,
        isOfficial: Bool = false
    ) {
        self.kind = kind
        self.site = site
        self.siteKey = siteKey
        self.name = name
        self.language = language
        self.isOfficial = isOfficial
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        site = try c.decode(String.self, forKey: .site)
        siteKey = try c.decode(String.self, forKey: .siteKey)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        // Defensive: a missing `is_official` must not fail the whole item
        // detail decode.
        isOfficial = try c.decodeIfPresent(Bool.self, forKey: .isOfficial) ?? false
    }
}

/// A local extras file (server `ItemExtraInfo`). `contentId` is a playable
/// watch target like any other item; `fileId` backs direct-stream affordances.
struct ItemExtra: Codable, Hashable, Identifiable {
    let contentId: String
    let kind: String
    let title: String?
    /// `durationSeconds` and `fileId` are `omitempty` server-side: absent at zero.
    let durationSeconds: Int?
    let fileId: Int?
    /// 16:9 card image: a sidecar beside the extra's file or a frame of the
    /// video. Absent when the server has none yet.
    @ArtworkURL var stillUrl: String? = nil
    var stillThumbhash: String? = nil
    var id: String { contentId }

    init(
        contentId: String,
        kind: String,
        title: String? = nil,
        durationSeconds: Int? = nil,
        fileId: Int? = nil,
        stillUrl: String? = nil,
        stillThumbhash: String? = nil
    ) {
        self.contentId = contentId
        self.kind = kind
        self.title = title
        self.durationSeconds = durationSeconds
        self.fileId = fileId
        self.stillUrl = stillUrl
        self.stillThumbhash = stillThumbhash
    }
}

struct AudiobookDetail: Codable, Hashable {
    let authors: [AudiobookPerson]
    let narrators: [AudiobookPerson]
    let publisher: String?
    let totalDurationSeconds: Int?
    let series: AudiobookSeriesGroup?
    let related: AudiobookRelatedContent?
    /// The recording's own cover, which the player shows. The page shows the
    /// book's. Nil on an edition's own page, where both are one.
    var editionPosterUrl: String? = nil

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        authors = try c.decodeIfPresent([AudiobookPerson].self, forKey: .authors) ?? []
        narrators = try c.decodeIfPresent([AudiobookPerson].self, forKey: .narrators) ?? []
        publisher = try c.decodeIfPresent(String.self, forKey: .publisher)
        totalDurationSeconds = try c.decodeIfPresent(Int.self, forKey: .totalDurationSeconds)
        series = try c.decodeIfPresent(AudiobookSeriesGroup.self, forKey: .series)
        related = try c.decodeIfPresent(AudiobookRelatedContent.self, forKey: .related)
        editionPosterUrl = try c.decodeIfPresent(String.self, forKey: .editionPosterUrl)
    }
}

struct AudiobookPerson: Codable, Identifiable, Hashable {
    let personId: String?
    let name: String
    @ArtworkURL var photoUrl: String? = nil
    let photoThumbhash: String?
    var id: String { personId ?? name }
}

struct AudiobookSeriesGroup: Codable, Hashable {
    let name: String?
    /// The book's own place, which can lie between two books. Only on a book.
    let index: Double?
    let entries: [AudiobookRelatedItem]

    init(name: String?, index: Double?, entries: [AudiobookRelatedItem]) {
        self.name = name
        self.index = index
        self.entries = entries
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        index = try c.decodeIfPresent(Double.self, forKey: .index)
        entries = try c.decodeIfPresent([AudiobookRelatedItem].self, forKey: .entries) ?? []
    }
}

struct AudiobookRelatedContent: Codable, Hashable {
    let alsoByAuthor: [AudiobookRelatedItem]
    let similar: [AudiobookRelatedItem]

    init(alsoByAuthor: [AudiobookRelatedItem], similar: [AudiobookRelatedItem]) {
        self.alsoByAuthor = alsoByAuthor
        self.similar = similar
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        alsoByAuthor = try c.decodeIfPresent([AudiobookRelatedItem].self, forKey: .alsoByAuthor) ?? []
        similar = try c.decodeIfPresent([AudiobookRelatedItem].self, forKey: .similar) ?? []
    }
}

struct AudiobookRelatedItem: Codable, Identifiable, Hashable {
    let contentId: String
    let title: String
    let year: Int?
    @ArtworkURL var posterUrl: String? = nil
    var posterThumbhash: String? = nil
    /// Its place in the series, which can lie between two books.
    let seriesIndex: Double?
    /// Length of its longest audiobook. Absent on a book without one.
    var durationSeconds: Double? = nil
    var id: String { contentId }
}

struct CastMember: Codable, Identifiable, Hashable {
    let name: String
    let character: String?
    let order: Int?
    let personId: String?
    let tmdbId: String?
    let tvdbId: String?
    let imdbId: String?
    @ArtworkURL var photoUrl: String? = nil
    let photoThumbhash: String?
    var id: String { personId ?? "\(name)-\(character ?? "")" }
}

struct CrewMember: Codable, Identifiable, Hashable {
    let name: String
    let job: String?
    let personId: String?
    let tmdbId: String?
    let tvdbId: String?
    let imdbId: String?
    @ArtworkURL var photoUrl: String? = nil
    let photoThumbhash: String?
    var id: String { "\(personId ?? name)-\(job ?? "")" }
}

struct Person: Identifiable, Hashable {
    let id: String
    let name: String
    let bio: String?
    let birthDate: String?
    let deathDate: String?
    let birthplace: String?
    @ArtworkURL var photoUrl: String? = nil
    let photoThumbhash: String?
    let tmdbId: String?
    let imdbId: String?
    let tvdbId: String?
}

struct Season: Codable, Identifiable, Hashable {
    let contentId: String
    let seasonNumber: Int
    let isSpecials: Bool?
    let title: String?
    let overview: String?
    let airDate: String?
    let episodeCount: Int
    @ArtworkURL var posterUrl: String? = nil
    let posterThumbhash: String?
    let userData: SeasonUserData?
    /// Localized fields ("overview") machine-translated by AI.
    var machineTranslatedFields: [String]? = nil
    var id: String { contentId }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        contentId = try c.decode(String.self, forKey: .contentId)
        seasonNumber = try c.decode(Int.self, forKey: .seasonNumber)
        isSpecials = try c.decodeIfPresent(Bool.self, forKey: .isSpecials)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        overview = try c.decodeIfPresent(String.self, forKey: .overview)
        airDate = try c.decodeIfPresent(String.self, forKey: .airDate)
        episodeCount = try c.decodeIfPresent(Int.self, forKey: .episodeCount) ?? 0
        posterUrl = try c.decode(ArtworkURL.self, forKey: .posterUrl).wrappedValue
        posterThumbhash = try c.decodeIfPresent(String.self, forKey: .posterThumbhash)
        userData = try c.decodeIfPresent(SeasonUserData.self, forKey: .userData)
        machineTranslatedFields = try c.decodeIfPresent([String].self, forKey: .machineTranslatedFields)
    }
}

extension Array where Element == Season {
    /// Seasons the library holds, not counting Specials. The series' own
    /// `seasonCount` is the metadata provider's total, which can name
    /// seasons the library does not have.
    var librarySeasonCount: Int {
        filter { $0.isSpecials != true && $0.seasonNumber != 0 }.count
    }

    /// Specials lead, then numbered seasons ascending.
    func sortedForDisplay() -> [Season] {
        sorted { lhs, rhs in
            let lhsSpecials = lhs.isSpecials == true || lhs.seasonNumber == 0
            let rhsSpecials = rhs.isSpecials == true || rhs.seasonNumber == 0
            if lhsSpecials != rhsSpecials { return lhsSpecials }
            if lhs.seasonNumber != rhs.seasonNumber { return lhs.seasonNumber < rhs.seasonNumber }
            if (lhs.title ?? "") != (rhs.title ?? "") { return (lhs.title ?? "") < (rhs.title ?? "") }
            return lhs.contentId < rhs.contentId
        }
    }

    /// The season a viewer resumes in: one with an episode in progress, then
    /// the first partially watched season, then the first unplayed numbered
    /// season (Specials only once every numbered season is played), then the
    /// first season.
    func preferredResumeSeason() -> Season? {
        if let inProgress = first(where: { ($0.userData?.inProgressCount ?? 0) > 0 }) {
            return inProgress
        }
        if let partial = first(where: {
            guard let ud = $0.userData else { return false }
            let watched = ud.watchedCount ?? 0
            return watched > 0 && watched < $0.episodeCount
        }) {
            return partial
        }
        // Specials sort first for display, but a fresh series should open on
        // its first numbered season rather than the specials bucket. Once
        // every numbered season is played, an unplayed Specials still wins
        // over a fully watched one.
        let regular = filter { !($0.isSpecials == true || $0.seasonNumber == 0) }
        let isUnplayed: (Season) -> Bool = { !($0.userData?.played ?? false) }
        if let firstUnplayed = regular.first(where: isUnplayed) ?? first(where: isUnplayed) {
            return firstUnplayed
        }
        return regular.first ?? first
    }
}

extension Array where Element == EpisodeListItem {
    /// The episode a viewer resumes with: the one in progress, then the first
    /// unwatched, then the first.
    func preferredResumeEpisode() -> EpisodeListItem? {
        first { $0.userData?.isInProgress == true }
            ?? first { !($0.userData?.played ?? false) }
            ?? first
    }
}

struct SeasonUserData: Codable, Hashable {
    let played: Bool
    let watchedCount: Int?
    let unplayedCount: Int?
    let inProgressCount: Int?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        played = try c.decodeIfPresent(Bool.self, forKey: .played) ?? false
        watchedCount = try c.decodeIfPresent(Int.self, forKey: .watchedCount)
        unplayedCount = try c.decodeIfPresent(Int.self, forKey: .unplayedCount)
        inProgressCount = try c.decodeIfPresent(Int.self, forKey: .inProgressCount)
    }
}

struct EpisodeListItem: Codable, Identifiable, Hashable {
    let contentId: String
    let seasonNumber: Int
    let episodeNumber: Int
    let title: String?
    let overview: String?
    let airDate: String?
    let runtime: Int?
    let imdbId: String?
    let tmdbId: String?
    let tvdbId: String?
    var stillIsEpisodeStill: Bool? = nil
    @ArtworkURL var stillUrl: String? = nil
    let stillThumbhash: String?
    let userData: LeafItemUserData?
    let files: [EpisodeFile]?
    /// Localized fields ("overview") machine-translated by AI.
    var machineTranslatedFields: [String]? = nil
    /// This profile's metadata language when the episode's description is
    /// not in it yet. The season's translation job covers it.
    var pendingTranslationLanguage: String? = nil
    /// The last episode this row's video plays when it holds several
    /// consecutive episodes (a multi-episode file); nil for a single episode.
    /// See `EpisodeRange`.
    var episodeNumberEnd: Int? = nil
    /// The later episodes the row's video also plays, in order. The season
    /// list leaves them out as rows of their own.
    var spannedEpisodes: [SpannedEpisode]? = nil
    var id: String { contentId }
}

/// A later episode a multi-episode row's video plays.
struct SpannedEpisode: Codable, Hashable {
    let contentId: String
    let episodeNumber: Int
    let title: String?
    let overview: String?
    /// This episode's fields machine-translated by AI (`overview`).
    var machineTranslatedFields: [String]? = nil
}

struct EpisodeFile: Codable, Hashable {
    let fileId: Int
    let resolution: String?
    let codecVideo: String?
    let hdr: Bool?
    let audioChannels: Int?
    let container: String?
    let fileSize: Int64?
}

struct FileVersion: Codable, Identifiable, Hashable {
    let fileId: Int
    let fileName: String?
    let resolution: String?
    let codecVideo: String?
    let codecAudio: String?
    let hdr: Bool?
    let container: String?
    let fileSize: Int64?
    let duration: Double?
    let bitrate: Int?
    let videoTracks: [VideoTrack]?
    let audioTracks: [AudioTrack]?
    let subtitleTracks: [SubtitleTrack]?
    let chapters: [VersionChapter]?
    let intro: TimeRange?
    let credits: TimeRange?
    let recap: TimeRange?
    /// Every marker occurrence, in source-time order. When present it
    /// replaces the singular fields above, which hold the first occurrence
    /// of each kind for older clients.
    let markerSegments: [PlaybackMarkerSegment]?
    let presentationKind: String?
    let presentationGroupKey: String?
    let presentationPartIndex: Int?
    let presentationPartTotal: Int?
    /// Server-current edition fields. `editionRaw` is the display label,
    /// while `editionKey` is the stable grouping key.
    let editionRaw: String?
    let editionKey: String?
    /// Server-resolved default audio track ordinal for this version.
    /// `var` so a read can fold in an audio pick the server has not stored
    /// yet (`TrackSelectionPersistence.Settlement`).
    var effectiveAudioTrackIndex: Int?
    var effectiveAudioLanguage: String?
    /// Whether the server publishes seek-bar previews for this file.
    let trickplayAvailable: Bool?
    var id: Int { fileId }
    var editionDisplayLabel: String {
        let trimmed = editionRaw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Standard" : trimmed
    }

    init(
        fileId: Int,
        fileName: String?,
        resolution: String?,
        codecVideo: String?,
        codecAudio: String?,
        hdr: Bool?,
        container: String?,
        fileSize: Int64?,
        duration: Double?,
        bitrate: Int?,
        videoTracks: [VideoTrack]?,
        audioTracks: [AudioTrack]?,
        subtitleTracks: [SubtitleTrack]?,
        chapters: [VersionChapter]?,
        intro: TimeRange? = nil,
        credits: TimeRange? = nil,
        recap: TimeRange? = nil,
        markerSegments: [PlaybackMarkerSegment]? = nil,
        presentationKind: String? = nil,
        presentationGroupKey: String? = nil,
        presentationPartIndex: Int? = nil,
        presentationPartTotal: Int? = nil,
        editionRaw: String? = nil,
        editionKey: String? = nil,
        effectiveAudioTrackIndex: Int? = nil,
        effectiveAudioLanguage: String? = nil,
        trickplayAvailable: Bool? = nil
    ) {
        self.fileId = fileId
        self.fileName = fileName
        self.resolution = resolution
        self.codecVideo = codecVideo
        self.codecAudio = codecAudio
        self.hdr = hdr
        self.container = container
        self.fileSize = fileSize
        self.duration = duration
        self.bitrate = bitrate
        self.videoTracks = videoTracks
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
        self.chapters = chapters
        self.intro = intro
        self.credits = credits
        self.recap = recap
        self.markerSegments = markerSegments
        self.presentationKind = presentationKind
        self.presentationGroupKey = presentationGroupKey
        self.presentationPartIndex = presentationPartIndex
        self.presentationPartTotal = presentationPartTotal
        self.editionRaw = editionRaw
        self.editionKey = editionKey
        self.effectiveAudioTrackIndex = effectiveAudioTrackIndex
        self.effectiveAudioLanguage = effectiveAudioLanguage
        self.trickplayAvailable = trickplayAvailable
    }
}

struct PlaybackVariant: Codable, Hashable {
    let variantId: String
    let editionRaw: String?
    let editionKey: String?
    let presentationKind: String?
    let presentationGroupKey: String?
    let partCount: Int
    let totalDuration: Double?
    let defaultFileId: Int?
    let parts: [PlaybackVariantPart]
}

struct PlaybackVariantPart: Codable, Hashable {
    let partIndex: Int
    let defaultFileId: Int?
    let totalDuration: Double?
    let versions: [FileVersion]
}

struct VersionChapter: Codable, Hashable {
    let index: Int
    let title: String?
    let startSeconds: Double
    let endSeconds: Double?
    let source: String?
    let thumbnailUrl: String?
    let thumbnailThumbhash: String?
}

struct VideoTrack: Codable, Identifiable, Hashable {
    let index: Int?
    let codec: String?
    let width: Int?
    let height: Int?
    let interlaced: Bool?
    /// Server emits this as a string (e.g. "23.976"), not a number.
    let frameRate: String?
    let bitrate: Int?
    let profile: String?
    let level: Int?
    let bitDepth: Int?
    let colorRange: String?
    let colorSpace: String?
    let colorPrimaries: String?
    let colorTransfer: String?
    let videoRange: String?
    /// The server's finer class of the range ("HDR10", "HDR10Plus", "HLG",
    /// "DOVIWithHDR10", …); `videoRange` only tells HDR from Dolby Vision.
    let videoRangeType: String?
    let dolbyVision: String?
    /// The stream carries HDR10+ dynamic metadata, on its own or beside
    /// Dolby Vision.
    let hdr10Plus: Bool?
    let title: String?
    let language: String?
    var id: Int { index ?? 0 }
}

struct AudioTrack: Codable, Identifiable, Hashable {
    let index: Int?
    let codec: String?
    let channels: Int?
    /// Server field is `layout`, not `channel_layout`.
    let channelLayout: String?
    let bitrate: Int?
    let sampleRate: Int?
    let language: String?
    let title: String?
    /// Raw stream title as probed, distinct from the cleaned `title`.
    /// The server's audio-pref signature match compares both fields
    /// separately, so persisted track choices must echo each back.
    let embeddedTitle: String?
    /// Server field is the reserved word `default`.
    let isDefault: Bool?
    var id: Int { index ?? 0 }

    enum CodingKeys: String, CodingKey {
        case index
        case codec
        case channels
        case channelLayout = "layout"
        case bitrate
        case sampleRate
        case language
        case title
        case embeddedTitle
        case isDefault = "default"
    }
}

struct SubtitleTrack: Codable, Identifiable, Hashable {
    /// Optional because the server emits `"index,omitempty"` — a subtitle with
    /// stream index 0, or an external sub that has no ffmpeg stream index,
    /// arrives without the field.
    let index: Int?
    let codec: String?
    let language: String?
    let title: String?
    /// Raw stream title as probed, distinct from the cleaned `title`.
    let embeddedTitle: String?
    let forced: Bool?
    /// SDH flag — carried into persisted subtitle-pref signatures.
    let hearingImpaired: Bool?
    /// Server field is the reserved word `default`.
    let isDefault: Bool?
    let external: Bool?
    let externalPath: String?
    var id: String { "\(index ?? -1)|\(externalPath ?? "")" }

    /// The FFmpeg stream index the detail selector and player use to select
    /// this track. The server emits `index,omitempty`, so an embedded track at
    /// stream 0 arrives with no `index`; embedded is the only case where nil
    /// means 0. External sidecars have no stream index and stay nil.
    var selectionIndex: Int? {
        if let index { return index }
        return external == true ? nil : 0
    }

    /// An embedded track the server stored with no codec: its probe didn't
    /// recognize the format (a Matroska S_TEXT/WEBVTT track, for one), so the
    /// server can neither deliver nor burn it in, and a start or switch that
    /// asks for it is refused (`subtitle_codec_unsupported`). The same rule
    /// marks the player's inventory rows (`ApplePlaybackV3PlanAdapter`).
    var hasUnsupportedFormat: Bool {
        external != true && (codec?.trimmingCharacters(in: .whitespaces) ?? "").isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case index
        case codec
        case language
        case title
        case embeddedTitle
        case forced
        case hearingImpaired
        case isDefault = "default"
        case external
        // `.convertFromSnakeCase` rewrites `file_name` to `fileName` before
        // key matching.
        case externalPath = "fileName"
    }
}

struct SubtitleInfoBasic: Codable, Hashable {
    let source: String?
    let language: String?
    let codec: String?
    let forced: Bool?
    let title: String?
}

struct TimeRange: Codable, Hashable {
    let start: Double
    let end: Double
}

struct LeafItemUserData: Codable, Hashable {
    let played: Bool
    let isInProgress: Bool?
    let positionSeconds: Double?
    let durationSeconds: Double?
    let lastFileId: Int?
    let lastResolution: String?
    /// The edition of the version last played.
    let lastEditionKey: String?

    /// A position Resume would offer (`PlaybackResumePoint`). Only then does
    /// Auto stay on a later multipart part last played; otherwise it starts
    /// at part 1. `played` is ignored: the server zeroes the position when a
    /// title is finished and keeps the flag through a rewatch.
    var hasResumePoint: Bool {
        PlaybackResumePoint.position(positionSeconds, duration: durationSeconds) != nil
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        played = try c.decodeIfPresent(Bool.self, forKey: .played) ?? false
        isInProgress = try c.decodeIfPresent(Bool.self, forKey: .isInProgress)
        positionSeconds = try c.decodeIfPresent(Double.self, forKey: .positionSeconds)
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        lastFileId = try c.decodeIfPresent(Int.self, forKey: .lastFileId)
        lastResolution = try c.decodeIfPresent(String.self, forKey: .lastResolution)
        lastEditionKey = try c.decodeIfPresent(String.self, forKey: .lastEditionKey)
    }
}

// MARK: - Playback

struct PlaybackSessionResponse {
    let sessionId: String
    let userId: Int?
    let profileId: String?
    let mediaFileId: Int?
    let playMethod: String
    /// Mutable so the session bridge can overwrite the server-returned
    /// resume point when the caller forces "Start Over" without
    /// reconstructing the whole struct.
    var position: Double
    let isPaused: Bool?
    let streamUrl: String
    let audioTrackIndex: Int?
    let durationSeconds: Double?
    var timelineOffsetSeconds: Double
    let subtitleUrls: [SubtitleUrl]?
    let playbackInfo: PlaybackInfo?

    init(
        sessionId: String,
        userId: Int?,
        profileId: String?,
        mediaFileId: Int?,
        playMethod: String,
        position: Double,
        isPaused: Bool?,
        streamUrl: String,
        audioTrackIndex: Int?,
        durationSeconds: Double?,
        timelineOffsetSeconds: Double = 0,
        subtitleUrls: [SubtitleUrl]?,
        playbackInfo: PlaybackInfo?
    ) {
        self.sessionId = sessionId
        self.userId = userId
        self.profileId = profileId
        self.mediaFileId = mediaFileId
        self.playMethod = playMethod
        self.position = position
        self.isPaused = isPaused
        self.streamUrl = streamUrl
        self.audioTrackIndex = audioTrackIndex
        self.durationSeconds = durationSeconds
        self.timelineOffsetSeconds = timelineOffsetSeconds
        self.subtitleUrls = subtitleUrls
        self.playbackInfo = playbackInfo
    }
}

struct PlaybackInfo: Codable, Hashable {
    let streamType: String?
    let transcodeAudio: Bool?
    let videoCodec: String?
    let audioCodec: String?
}

struct SubtitleUrl: Codable, Identifiable, Hashable {
    let index: Int
    let language: String?
    let codec: String?
    let label: String?
    let source: String?
    let forced: Bool?
    let `default`: Bool?
    let hearingImpaired: Bool?
    let fontBundleUrl: String?
    let url: String
    var id: Int { index }

    init(
        index: Int,
        language: String?,
        codec: String?,
        label: String?,
        source: String?,
        forced: Bool?,
        `default`: Bool? = nil,
        hearingImpaired: Bool? = nil,
        fontBundleUrl: String? = nil,
        url: String
    ) {
        self.index = index
        self.language = language
        self.codec = codec
        self.label = label
        self.source = source
        self.forced = forced
        self.default = `default`
        self.hearingImpaired = hearingImpaired
        self.fontBundleUrl = fontBundleUrl
        self.url = url
    }
}

// MARK: - Watch Detail

struct WatchDetail {
    let contentId: String
    let type: String
    let title: String
    let year: Int?
    let overview: String?
    var versions: [FileVersion]
    let subtitles: [SubtitleInfoBasic]?
    let intro: TimeRange?
    let credits: TimeRange?
    var recap: TimeRange? = nil
    let userData: LeafItemUserData?
    let seriesId: String?
    let seriesTitle: String?
    let seasonNumber: Int?
    let episodeNumber: Int?
    /// The series' episode labels ("air_date") and the episode's air date,
    /// from `/watch`; the player names a date-labeled episode by its date.
    /// Nil offline and from older servers: the player shows the numbers.
    var episodeLabels: String? = nil
    var airDate: String? = nil
    /// Server-resolved subtitle policy for this content. Computed from
    /// per-series → library → profile prefs cascade. Absent when the
    /// user hasn't configured anything that applies. Consumed by the
    /// player at track-discovery time to auto-pick the right track.
    /// The pick-derived fields (and `versions`) are `var` so a read can fold
    /// in a pick the server has not stored yet
    /// (`TrackSelectionPersistence.Settlement`).
    var effectiveSubtitleLanguage: String?
    var effectiveSubtitleMode: String?
    let effectiveShowForcedSubtitles: Bool?
    var effectiveSubtitleTrackSignature: SubtitleTrackSignature?
    /// The server's watch choices; their order breaks the last tie between
    /// cuts. Nil from servers that predate it.
    var playbackVariants: [PlaybackVariant]? = nil
    /// Audio track ordinals folded in from unsettled local writes
    /// (`TrackSelectionPersistence.Settlement`), keyed by `fileId`. Unlike a
    /// server-resolved `effectiveAudioTrackIndex`, these are explicit viewer
    /// choices not yet stored on the server and must be sent at playback start.
    var unsettledAudioTrackIndexByFileId: [Int: Int] = [:]

    /// "Show forced subtitles" for this content. The server omits
    /// `effective_show_forced_subtitles` when no stored setting applies, and
    /// the contract default is on, as web and the Jellyfin layer read it.
    var showsForcedSubtitles: Bool { effectiveShowForcedSubtitles ?? true }
}

// MARK: - Collections

struct UserCollection: Codable, Identifiable {
    let id: String
    let name: String
    let collectionType: String?
    let createdAt: String?
    let description: String?
    let groupId: String?
    let sortOrder: Int?
    let itemCount: Int?
    @ArtworkURL var posterUrl: String? = nil
    let posterThumbhash: String?
    let includeInServerCollections: Bool?
    var isShared: Bool? = nil
    var creatorProfileId: String? = nil
    var profileId: String? = nil
    var contains: Bool? = nil

    /// True when the acting profile created this collection and can mutate it.
    /// Older servers without `creator_profile_id` only return the acting profile's own collections.
    func isOwnedBy(profileId activeProfileId: String?) -> Bool {
        guard let creator = creatorProfileId, !creator.isEmpty else { return true }
        guard let activeProfileId, !activeProfileId.isEmpty else { return false }
        return creator == activeProfileId
    }
}

/// A user-defined grouping bucket for personal collections: the v2
/// `CollectionGroup` shape (`/api/v2/collections` `groups[*]`).
struct CollectionGroup: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let slug: String?
    let defaultSortMode: String?
    let sortOrder: Int?
}

// MARK: - Libraries

struct Library: Codable, Identifiable, Hashable {
    let id: Int
    let name: String
    let type: String
    let sortOrder: Int?
    @ArtworkURL var posterUrl: String? = nil
    /// What a books library holds. Nil on every other type.
    var bookFormats: [BookFormat]? = nil

    var isMovieLibrary: Bool { SiloMediaType.isMovieLibrary(type) }
    /// A books library with audiobooks, or an audiobook library of an older
    /// server. A books library that doesn't say what it holds counts, so it
    /// can't disappear.
    var isAudiobookLibrary: Bool {
        if SiloMediaType.isBooksLibrary(type) { return bookFormats?.contains(.audiobook) ?? true }
        return SiloMediaType.isAudiobook(type)
    }
    var isSeriesLibrary: Bool { SiloMediaType.isSeries(type) }
    var isMixedLibrary: Bool { SiloMediaType.isMixedLibrary(type) }
    /// Whether the apps show the library. One that holds only ebooks stays
    /// out: no app reads them.
    var isSupportedLibrary: Bool {
        SiloMediaType.isBooksLibrary(type) ? isAudiobookLibrary : SiloMediaType.isSupportedLibrary(type)
    }
}

/// The viewer's supported libraries, built from `GET /api/v2/user/libraries`
/// by `SiloAPI.libraries()`. Not a wire model; the v2 rows are
/// `APIv2UserLibrary`.
struct LibrariesResponse: Codable {
    let libraries: [Library]
    /// Whether any of the viewer's libraries has ebooks, also one the apps
    /// don't show. Nil when a books library doesn't say what it holds, and in
    /// a response stored before this was kept.
    let hasEbooks: Bool?

    init(libraries: [Library]) {
        self.libraries = libraries.filter(\.isSupportedLibrary)
        if libraries.contains(where: { $0.bookFormats?.contains(.ebook) == true || SiloMediaType.isEbook($0.type) }) {
            hasEbooks = true
        } else {
            let isUnknown = libraries.contains { SiloMediaType.isBooksLibrary($0.type) && $0.bookFormats == nil }
            hasEbooks = isUnknown ? nil : false
        }
    }

    /// Whether a list can hold ebooks: one of everything, or one of a single
    /// library. Also true when that isn't known.
    func mayHoldEbooks(inLibrary libraryId: String?) -> Bool {
        guard let library = libraries.first(where: { String($0.id) == libraryId }) else { return hasEbooks != false }
        return SiloMediaType.isBooksLibrary(library.type) && library.bookFormats?.contains(.ebook) != false
    }
}

/// Type of a library collection. Wire values are the plural forms
/// (`regular`, `user_collections`); the catalog endpoint's `source`
/// query parameter uses the singular forms — see [catalogSource].
enum LibraryCollectionKind: String, Codable, Hashable {
    case regular
    case userCollections = "user_collections"

    /// Value to pass as the `source` query parameter when resolving
    /// collection items through the unified `/api/v2/catalog` endpoint.
    var catalogSource: String {
        switch self {
        case .regular: return "library_collection"
        case .userCollections: return "user_collection"
        }
    }
}

/// What a collection's own page shows beside its name. Empty strings from the
/// server mean none.
struct CollectionDetails: Hashable {
    let description: String?
    let backdropUrl: String?
    let backdropThumbhash: String?

    init(description: String?, backdropUrl: String? = nil, backdropThumbhash: String? = nil) {
        let trimmed = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.description = trimmed?.isEmpty == false ? trimmed : nil
        self.backdropUrl = backdropUrl?.isEmpty == false ? backdropUrl : nil
        self.backdropThumbhash = backdropThumbhash
    }
}

struct LibraryCollection: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let collectionType: String?
    let itemCount: Int?
    @ArtworkURL var posterUrl: String? = nil
    let posterThumbhash: String?
    /// Set from the Collections tab group that holds the card. Nil means
    /// regular.
    let kind: LibraryCollectionKind?
    /// Creator profile id, populated only for [LibraryCollectionKind.userCollections].
    let creatorProfileId: String?
    /// Library IDs that contain this curated server collection when reported by the server.
    let libraryIds: [String]?
    /// Only the library's Collections tab sends these, for curated collections.
    var details: CollectionDetails? = nil

    var parsedLibraryIds: Set<Int> {
        Set((libraryIds ?? []).compactMap(Int.init))
    }

    /// Server emits `title`, not `name`. All other fields go through the
    /// shared `.convertFromSnakeCase` strategy — camelCase raw values
    /// match the strategy-converted wire keys.
    enum CodingKeys: String, CodingKey {
        case id
        case name = "title"
        case collectionType
        case itemCount
        case posterUrl
        case posterThumbhash
        case kind
        case creatorProfileId
        case libraryIds
    }

    /// Convenience initializer for code that constructs from a wire
    /// payload (e.g. flat fallback path) without round-tripping JSON.
    init(
        id: String,
        name: String,
        collectionType: String? = nil,
        itemCount: Int? = nil,
        posterUrl: String? = nil,
        posterThumbhash: String? = nil,
        kind: LibraryCollectionKind? = nil,
        creatorProfileId: String? = nil,
        libraryIds: [String]? = nil,
        details: CollectionDetails? = nil
    ) {
        self.details = details
        self.id = id
        self.name = name
        self.collectionType = collectionType
        self.itemCount = itemCount
        self.posterUrl = posterUrl
        self.posterThumbhash = posterThumbhash
        self.kind = kind
        self.creatorProfileId = creatorProfileId
        self.libraryIds = libraryIds
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        collectionType = try c.decodeIfPresent(String.self, forKey: .collectionType)
        itemCount = try c.decodeIfPresent(Int.self, forKey: .itemCount)
        posterUrl = try c.decode(ArtworkURL.self, forKey: .posterUrl).wrappedValue
        posterThumbhash = try c.decodeIfPresent(String.self, forKey: .posterThumbhash)
        // Tolerate unknown raw values by decoding through String first —
        // unrecognized kinds become nil rather than aborting the whole
        // collection decode.
        if let raw = try c.decodeIfPresent(String.self, forKey: .kind) {
            kind = LibraryCollectionKind(rawValue: raw)
        } else {
            kind = nil
        }
        creatorProfileId = try c.decodeIfPresent(String.self, forKey: .creatorProfileId)
        libraryIds = try c.decodeIfPresent([String].self, forKey: .libraryIds)
    }
}

/// Runtime-synthesized response from `SiloAPI.libraryCollections`, mapped
/// from the v2 `APIv2LibraryCollectionTab` at the API boundary.
struct LibraryCollectionsResponse {
    let collections: [LibraryCollection]
    /// Ordered render sections. Empty when the server has no groups
    /// configured — use [resolvedSections] to get a render-ready list that
    /// transparently wraps the flat case.
    let sections: [LibraryCollectionSection]

    /// Render-ready sections: server-provided groups when present,
    /// otherwise a single anonymous section wrapping the flat list.
    var resolvedSections: [LibraryCollectionSection] {
        if !sections.isEmpty { return sections }
        if collections.isEmpty { return [] }
        return [LibraryCollectionSection(
            id: "__flat__",
            name: "",
            kind: .regular,
            collections: collections
        )]
    }
}

// MARK: - Seasons / Episodes

struct SeasonsResponse {
    let seasons: [Season]

    init(seasons: [Season]) { self.seasons = seasons }
}

struct EpisodesResponse {
    let episodes: [EpisodeListItem]

    init(episodes: [EpisodeListItem]) { self.episodes = episodes }
}

// MARK: - Collection Create

/// `POST /api/v2/collections` body.
struct CreateCollectionRequest: Encodable {
    let name: String
    let collectionType: String
}

// MARK: - User Info

struct UserInfo: Sendable {
    let id: String?
    let username: String
    let isAdmin: Bool?
}

// MARK: - Collections Response (array wrapper)

/// The personal-collections page as the screen caches it
/// (`CacheKey.collections`), built from ``APIv2PersonalCollections``.
struct CollectionsResponse {
    let collections: [UserCollection]?
    let groups: [CollectionGroup]?

    init(collections: [UserCollection]?, groups: [CollectionGroup]?) {
        self.collections = collections
        self.groups = groups
    }
}

// MARK: - Collection group requests

/// `POST /api/v2/collections/groups` and `PATCH /api/v2/collections/groups/{id}`
/// body. On create the server derives the slug.
struct CollectionGroupNameBody: Encodable {
    let name: String
}

/// Move-to-group payload. Always serializes `group_id`, including the
/// JSON `null` literal when [groupId] is nil — the server needs to
/// distinguish "clear group" from "don't change group", and the default
/// synthesized `encode(to:)` would otherwise drop the nil via
/// `encodeIfPresent`.
struct UpdateUserCollectionGroupBody: Encodable {
    let groupId: String?

    enum CodingKeys: String, CodingKey {
        case groupId
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let groupId {
            try c.encode(groupId, forKey: .groupId)
        } else {
            try c.encodeNil(forKey: .groupId)
        }
    }
}
