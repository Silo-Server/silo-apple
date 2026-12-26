import Foundation

// A book is a catalog item without files. The audiobooks and ebooks people
// have of it are its editions, items of their own that a client plays and
// downloads. `TitleIdentity` decides which of the two IDs a request names.

/// A format a library or a book holds. The apps play audiobooks; none of them
/// reads ebooks.
enum BookFormat: String, Codable, Hashable, CaseIterable {
    case audiobook, ebook
}

extension KeyedDecodingContainer {
    /// A list of formats, without the ones this app doesn't know. Nil when
    /// the member is absent.
    func decodeBookFormats(forKey key: Key) throws -> [BookFormat]? {
        try decodeIfPresent([String].self, forKey: key)?.compactMap(BookFormat.init(rawValue:))
    }
}

/// What a book's card says about its editions. Everything but `formats`
/// describes the edition that the card's `playContentId` names: the one the
/// profile used last, else an audiobook before an ebook.
struct BookCard: Codable, Hashable {
    let formats: [BookFormat]
    let format: BookFormat?
    let durationSeconds: Double?
    let progressRatio: Double?
    /// The audiobook to play and describe instead, when `format` is ebook.
    let audiobook: Audiobook?

    struct Audiobook: Codable, Hashable {
        let contentId: String
        let durationSeconds: Double?
        let progressRatio: Double?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formats = try c.decodeBookFormats(forKey: .formats) ?? []
        format = try c.decodeIfPresent(String.self, forKey: .format).flatMap(BookFormat.init(rawValue:))
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        progressRatio = try c.decodeIfPresent(Double.self, forKey: .progressRatio)
        audiobook = try c.decodeIfPresent(Audiobook.self, forKey: .audiobook)
    }
}

/// What the page of a book shows besides what every item has.
struct BookDetail: Codable, Hashable {
    let authors: [AudiobookPerson]
    /// Everyone who reads one of the editions.
    let narrators: [AudiobookPerson]
    let series: AudiobookSeriesGroup?
    let related: AudiobookRelatedContent?
    /// Audiobooks first, each format in the order the server found them.
    private(set) var editions: [BookEdition]
    /// The edition a button for each format opens.
    let playContentIds: PlayContentIds?

    struct PlayContentIds: Codable, Hashable {
        let audiobook: String?
        let ebook: String?
    }

    init(
        authors: [AudiobookPerson] = [],
        narrators: [AudiobookPerson] = [],
        series: AudiobookSeriesGroup? = nil,
        related: AudiobookRelatedContent? = nil,
        editions: [BookEdition],
        playContentIds: PlayContentIds? = nil
    ) {
        self.authors = authors
        self.narrators = narrators
        self.series = series
        self.related = related
        self.editions = editions
        self.playContentIds = playContentIds
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        authors = try c.decodeIfPresent([AudiobookPerson].self, forKey: .authors) ?? []
        narrators = try c.decodeIfPresent([AudiobookPerson].self, forKey: .narrators) ?? []
        series = try c.decodeIfPresent(AudiobookSeriesGroup.self, forKey: .series)
        related = try c.decodeIfPresent(AudiobookRelatedContent.self, forKey: .related)
        editions = try c.decodeIfPresent([BookEdition].self, forKey: .editions) ?? []
        playContentIds = try c.decodeIfPresent(PlayContentIds.self, forKey: .playContentIds)
    }

    /// Takes over a place the player saved after the book was read.
    mutating func follow(_ place: AudiobookPlace) {
        guard let index = editions.firstIndex(where: { $0.contentId == place.contentId }) else { return }
        editions[index].follow(place)
    }

    /// The editions the apps show: the ones they can play.
    var audiobooks: [BookEdition] { editions.filter { $0.format == .audiobook } }

    /// The edition the page shows: the one asked for, else the one the server
    /// would play, else the first. One that can play goes before one without
    /// a file, unless that was asked for. Only for showing the page: an
    /// action names the edition it was started for.
    func shownAudiobook(preferring editionId: String?) -> BookEdition? {
        let audiobooks = audiobooks
        if let asked = audiobooks.first(where: { $0.contentId == editionId }) { return asked }
        let playable = audiobooks.filter { !$0.files.isEmpty }
        return playable.first { $0.contentId == playContentIds?.audiobook } ?? playable.first ?? audiobooks.first
    }
}

/// An audiobook or ebook on the page of its book. Its ID opens a player and
/// names a download; its progress is its own.
struct BookEdition: Codable, Hashable, Identifiable {
    let contentId: String
    /// Nil for a format this app doesn't know.
    let format: BookFormat?
    /// Only when it is not the book's title.
    let title: String?
    let narrators: [AudiobookPerson]
    let publisher: String?
    let year: Int?
    let language: String?
    @ArtworkURL var posterUrl: String? = nil
    let posterThumbhash: String?
    let durationSeconds: Double?
    /// An audiobook's files play one after the other in this order.
    let files: [BookEditionFile]
    /// Over all files, in order. Times count from the start of the first.
    let chapters: [BookChapter]
    /// The profile finished this edition.
    private(set) var played: Bool
    private(set) var progressRatio: Double?
    /// Where the profile is, on the timeline of `chapters`: resume here, also
    /// in one finished before. Absent unless it is part way.
    private(set) var positionSeconds: Double?
    let lastUsedAt: String?

    var id: String { contentId }

    /// As the server does with a saved place: one at the end finishes the
    /// edition and leaves no place in it.
    fileprivate mutating func follow(_ place: AudiobookPlace) {
        let isAtEnd = AudiobookProgress.isFinished(played: false, position: place.position, totalDuration: place.duration)
        played = played || isAtEnd
        positionSeconds = isAtEnd || place.position <= 0 ? nil : place.position
        progressRatio = positionSeconds.flatMap { place.duration > 0 ? min(1, $0 / place.duration) : nil }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        contentId = try c.decode(String.self, forKey: .contentId)
        format = try c.decodeIfPresent(String.self, forKey: .format).flatMap(BookFormat.init(rawValue:))
        title = try c.decodeIfPresent(String.self, forKey: .title)
        narrators = try c.decodeIfPresent([AudiobookPerson].self, forKey: .narrators) ?? []
        publisher = try c.decodeIfPresent(String.self, forKey: .publisher)
        year = try c.decodeIfPresent(Int.self, forKey: .year)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        posterUrl = try c.decode(ArtworkURL.self, forKey: .posterUrl).wrappedValue
        posterThumbhash = try c.decodeIfPresent(String.self, forKey: .posterThumbhash)
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        files = try c.decodeIfPresent([BookEditionFile].self, forKey: .files) ?? []
        chapters = try c.decodeIfPresent([BookChapter].self, forKey: .chapters) ?? []
        played = try c.decodeIfPresent(Bool.self, forKey: .played) ?? false
        progressRatio = try c.decodeIfPresent(Double.self, forKey: .progressRatio)
        positionSeconds = try c.decodeIfPresent(Double.self, forKey: .positionSeconds)
        lastUsedAt = try c.decodeIfPresent(String.self, forKey: .lastUsedAt)
    }
}

struct BookEditionFile: Codable, Hashable {
    let fileId: Int
    let fileName: String?
    let container: String?
    let fileSize: Int64?
    let durationSeconds: Double?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fileId = try c.decodeFileID(forKey: .fileId)
        fileName = try c.decodeIfPresent(String.self, forKey: .fileName)
        container = try c.decodeIfPresent(String.self, forKey: .container)
        fileSize = try c.decodeIfPresent(Int64.self, forKey: .fileSize)
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds)
    }
}

struct BookChapter: Codable, Hashable {
    /// Counts from 0, over all files.
    let index: Int
    /// Absent when the file does not name it.
    let title: String?
    let startSeconds: Double
    let endSeconds: Double?
    let fileId: Int

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = try c.decode(Int.self, forKey: .index)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        startSeconds = try c.decode(Double.self, forKey: .startSeconds)
        endSeconds = try c.decodeIfPresent(Double.self, forKey: .endSeconds)
        fileId = try c.decodeFileID(forKey: .fileId)
    }
}

private extension KeyedDecodingContainer {
    /// The API sends file IDs as strings; a cached page holds an Int. A value
    /// the player can't address fails the page: without that file the book's
    /// later chapters would be in the wrong place.
    func decodeFileID(forKey key: Key) throws -> Int {
        if let number = try? decode(Int.self, forKey: key) { return number }
        let raw = try decode(String.self, forKey: key)
        guard let number = Int(raw), number > 0, String(number) == raw else {
            throw APIv2Error.unsupportedCatalogReadValue
        }
        return number
    }
}

extension ItemDetail {
    /// The page of one of this book's audiobooks, in the shape an audiobook's
    /// own page has: the edition's ID, files, chapters, narrators and
    /// progress, with the book's title, text, people and rows. Everything
    /// that plays, downloads or saves progress takes its ID from here, never
    /// from the book.
    func audiobookPage(of edition: BookEdition) -> ItemDetail? {
        guard let book, edition.format == .audiobook else { return nil }
        let cover = edition.posterUrl.flatMap { $0.isEmpty ? nil : $0 }
        var page = ItemDetail(
            contentId: edition.contentId,
            type: BookFormat.audiobook.rawValue,
            status: status,
            title: title,
            sortTitle: sortTitle,
            originalTitle: originalTitle,
            originalLanguage: originalLanguage,
            showStatus: nil,
            year: edition.year ?? year,
            overview: overview,
            tagline: tagline,
            runtime: nil,
            contentRating: contentRating,
            advisoryAge: advisoryAge,
            advisorySource: advisorySource,
            genres: genres,
            ratingImdb: nil,
            ratingTmdb: nil,
            ratingRtCritic: nil,
            ratingRtAudience: nil,
            imdbId: nil,
            tmdbId: nil,
            tvdbId: nil,
            cast: cast,
            crew: crew,
            studios: edition.publisher.map { [$0] },
            networks: nil,
            countries: countries,
            releaseDate: nil,
            firstAirDate: nil,
            lastAirDate: nil,
            posterUrl: posterUrl ?? cover,
            posterThumbhash: posterUrl == nil ? edition.posterThumbhash : posterThumbhash,
            backdropUrl: backdropUrl,
            backdropThumbhash: backdropThumbhash,
            logoUrl: logoUrl,
            seasonCount: nil,
            seriesId: nil,
            seriesTitle: nil,
            seasonNumber: nil,
            episodeNumber: nil,
            episodeCount: nil,
            airDate: nil,
            isSpecials: nil,
            userData: LeafItemUserData(edition: edition),
            versions: edition.playableParts,
            subtitles: nil,
            intro: nil,
            credits: nil,
            effectiveSubtitleMode: nil,
            effectiveShowForcedSubtitles: nil,
            effectiveSubtitleTrackSignature: nil,
            overlaySummary: nil,
            audiobook: AudiobookDetail(book: book, edition: edition),
            pendingTranslationLanguage: pendingTranslationLanguage
        )
        page.workId = contentId
        page.userState = userState
        page.machineTranslatedFields = machineTranslatedFields
        return page
    }
}

extension BookEdition {
    /// The files in the shape the player's timeline is built from: chapter
    /// times count from the start of their own file there.
    var playableParts: [FileVersion] {
        var offset = 0.0
        return files.enumerated().map { index, file in
            let start = offset
            offset += file.durationSeconds ?? 0
            return FileVersion(
                fileId: file.fileId,
                fileName: file.fileName,
                resolution: nil,
                codecVideo: nil,
                codecAudio: nil,
                hdr: nil,
                container: file.container,
                fileSize: file.fileSize,
                duration: file.durationSeconds,
                bitrate: nil,
                videoTracks: nil,
                audioTracks: nil,
                subtitleTracks: nil,
                chapters: chapters.filter { $0.fileId == file.fileId }.map { chapter in
                    VersionChapter(
                        index: chapter.index,
                        title: chapter.title,
                        startSeconds: chapter.startSeconds - start,
                        endSeconds: chapter.endSeconds.map { $0 - start },
                        source: nil,
                        thumbnailUrl: nil,
                        thumbnailThumbhash: nil
                    )
                },
                presentationKind: "audiobook_part",
                presentationPartIndex: index + 1,
                presentationPartTotal: files.count
            )
        }
    }
}

extension LeafItemUserData {
    init(edition: BookEdition) {
        played = edition.played
        isInProgress = edition.positionSeconds != nil
        positionSeconds = edition.positionSeconds
        durationSeconds = edition.durationSeconds
        lastFileId = nil
        lastResolution = nil
        lastEditionKey = nil
    }
}

extension AudiobookDetail {
    init(book: BookDetail, edition: BookEdition) {
        authors = book.authors
        narrators = edition.narrators
        publisher = edition.publisher
        totalDurationSeconds = edition.durationSeconds.map { Int($0) }
        series = book.series
        related = book.related
        editionPosterUrl = edition.posterUrl
    }
}
