import Foundation

/// Wire-only catalog reads from the v2 contract. These models deliberately do
/// not share the legacy watch/player ID or marker decoders. Calendar dates stay
/// strings; instants use the common HTTP decoder. Unknown enum values stay strings.
enum APIv2CatalogRead {
    struct CatalogItemDetail: Decodable {
        let advisoryAge: Int64?
        let advisorySource: String?
        let posterIsEpisodeStill: Bool?
        let backdropIsEpisodeStill: Bool?
        let airDate: String?
        let airTime: String?
        let airTimezone: String?
        let audiobook: AudiobookDetailExtension?
        let backdropThumbhash: String?
        @ArtworkURL var backdropUrl: String?
        /// The editions, people and rows of a book.
        let book: BookDetail?
        let cast: [CastCredit]
        let contentId: String
        let contentRating: String?
        let countries: [String]?
        let credits: Marker?
        let crew: [CrewCredit]
        let effectiveShowForcedSubtitles: Bool?
        let effectiveSubtitleMode: String?
        let effectiveSubtitleTrackSignature: WatchSubtitleSignature?
        let effectiveVersionHdr: Bool?
        let effectiveVersionResolution: String?
        let episodeCount: Int64?
        let episodeNumber: Int64?
        /// The series' episode labels: "air_date" or absent.
        let episodeLabels: String?
        let extras: [ItemExtraInfo]?
        let firstAirDate: String?
        let folderPaths: [String]?
        let genres: [String]
        let imdbId: String?
        let intro: Marker?
        let isSpecials: Bool?
        let lastAirDate: String?
        let lockedFields: [Int]?
        @ArtworkURL var logoUrl: String?
        /// Localized fields ("overview", "tagline") machine-translated by AI.
        let machineTranslatedFields: [String]?
        let networks: [String]?
        let originalLanguage: String?
        let originalTitle: String?
        let overlaySummary: CatalogItemOverlay?
        let overview: String?
        let pendingTranslationLanguage: String?
        let playContentId: String?
        let playbackVariants: [PlaybackVariant]?
        let posterThumbhash: String?
        @ArtworkURL var posterUrl: String?
        let ratingImdb: Double?
        let ratingRtAudience: Int64?
        let ratingRtCritic: Int64?
        let ratingTmdb: Double?
        /// The external ratings a title page shows, chosen, ordered and
        /// formatted by the server. Absent from servers that predate it.
        let ratings: [CatalogRating]?
        let releaseDate: String?
        let runtime: Int64?
        let seasonCount: Int64?
        let seasonNumber: Int64?
        let seriesId: String?
        /// Episode detail from servers with `episode_parent_artwork`.
        @ArtworkURL var seriesPosterUrl: String?
        let seriesPosterThumbhash: String?
        @ArtworkURL var seriesBackdropUrl: String?
        let seriesBackdropThumbhash: String?
        @ArtworkURL var seasonPosterUrl: String?
        let seasonPosterThumbhash: String?
        let seriesTitle: String?
        let showStatus: String?
        let sortTitle: String?
        let status: String
        let studios: [String]?
        let subtitles: [SubtitleInfo]
        let tagline: String?
        /// The server-resolved local theme set (inheritance already applied);
        /// absent when the server's optional theme lookup fails.
        let themes: ThemeSongSet?
        let title: String
        let tmdbId: String?
        let tvdbId: String?
        let `type`: String
        let userData: WatchRollup?
        /// The acting profile's own rating, 1 to 10 (stars times two); absent
        /// when unrated.
        let userRating: Int?
        let userState: CatalogItemUserState?
        let versions: [FileVersion]
        let videos: [ItemVideoInfo]?
        /// The book that an audiobook or ebook is an edition of; see
        /// `TitleIdentity.bookId(workId:workTitle:)`.
        let workId: String?
        let workTitle: String?
        let year: Int64?
    }

    struct Season: Decodable {
        let airDate: String?
        let contentId: String
        let episodeCount: Int64
        let isSpecials: Bool?
        let machineTranslatedFields: [String]?
        let overview: String?
        let posterThumbhash: String?
        @ArtworkURL var posterUrl: String?
        let seasonNumber: Int64
        let title: String
        let userData: WatchRollup?
    }

    struct Episode: Decodable {
        let stillIsEpisodeStill: Bool?
        let airDate: String?
        let contentId: String
        let episodeNumber: Int64
        /// The last episode this row's video plays (a multi-episode file);
        /// absent for a single episode.
        let episodeNumberEnd: Int64?
        let files: [EpisodeFile]?
        let imdbId: String?
        let machineTranslatedFields: [String]?
        let overview: String?
        let pendingTranslationLanguage: String?
        let runtime: Int64
        let seasonNumber: Int64
        /// The later episodes the row's video also plays, in order. The
        /// season list leaves them out as rows of their own.
        let spannedEpisodes: [SpannedEpisode]?
        let stillThumbhash: String?
        @ArtworkURL var stillUrl: String?
        let title: String
        let tmdbId: String?
        let tvdbId: String?
        let userData: WatchRollup?
    }

    struct SpannedEpisode: Decodable {
        let contentId: String
        let episodeNumber: Int64
        let machineTranslatedFields: [String]?
        let overview: String?
        let title: String
    }

    struct Person: Decodable {
        let bio: String?
        let birthDate: String?
        let birthplace: String?
        let deathDate: String?
        let id: String
        let imdbId: String?
        let name: String
        let photoThumbhash: String?
        @ArtworkURL var photoUrl: String?
        let tmdbId: String?
        let tvdbId: String?
    }

    struct AudioTrack: Decodable {
        let bitrate: Int64?
        let channels: Int64?
        let codec: String?
        let `default`: Bool
        let embeddedTitle: String?
        let language: String?
        let layout: String?
        let sampleRate: Int64?
        let title: String?
    }

    struct AudiobookDetailExtension: Decodable {
        let authors: [AudiobookPerson]
        let narrators: [AudiobookPerson]
        let publisher: String?
        let related: AudiobookRelatedContent
        let series: AudiobookSeriesGroup?
        let totalDurationSeconds: Int64
    }

    struct AudiobookPerson: Decodable {
        let name: String
        let personId: String?
        let photoThumbhash: String?
        @ArtworkURL var photoUrl: String?
    }

    struct AudiobookRelatedContent: Decodable {
        let alsoByAuthor: [AudiobookRelatedItem]
        let similar: [AudiobookRelatedItem]
    }

    struct AudiobookRelatedItem: Decodable {
        let contentId: String
        let durationSeconds: Double?
        @ArtworkURL var posterUrl: String?
        let posterThumbhash: String?
        /// Can lie between two books, such as 2.5.
        let seriesIndex: Double?
        let title: String
        let year: Int64?
    }

    struct AudiobookSeriesGroup: Decodable {
        let entries: [AudiobookRelatedItem]
        let name: String?
    }

    struct CatalogRating: Decodable {
        let display: String
        let name: String
        let score: Double
        let source: String
    }

    struct CastCredit: Decodable {
        let character: String
        let imdbId: String?
        let name: String
        let order: Int64
        let personId: String?
        let photoThumbhash: String?
        @ArtworkURL var photoUrl: String?
        let tmdbId: String?
        let tvdbId: String?
    }

    struct CatalogItemOverlay: Decodable {
        let aspectRatio: String?
        let audio: String?
        let audioChannels: String?
        let container: String?
        let edition: String?
        let hdr: String?
        let multiAudio: Bool?
        let multiSub: Bool?
        let releaseType: String?
        let resolution: String?
        let videoCodec: String?
    }

    struct CatalogItemUserState: Decodable {
        let inWatchlist: Bool
        let isFavorite: Bool
        /// Required since the server added Not interested; absent before.
        let notInterested: Bool?
        let played: Bool
        /// Present on a series or season the profile has not finished.
        let unplayedCount: Int64?
        let watchedCount: Int64?
    }

    struct CrewCredit: Decodable {
        let imdbId: String?
        let job: String
        let name: String
        let personId: String?
        let photoThumbhash: String?
        @ArtworkURL var photoUrl: String?
        let tmdbId: String?
        let tvdbId: String?
    }

    struct EpisodeFile: Decodable {
        let audioChannels: Int64?
        let codecVideo: String?
        let container: String?
        let fileId: String
        let fileSize: Int64
        let hdr: Bool
        let resolution: String?
    }

    struct FileVersion: Decodable {
        let addedAt: Date
        let audioTracks: [AudioTrack]?
        let bitrate: Int64
        let chapters: [VersionChapter]?
        let codecAudio: String
        let codecVideo: String
        let container: String
        let credits: Marker?
        let recap: Marker?
        let duration: Int64
        let editionKey: String?
        let editionRaw: String?
        let effectiveAudioLanguage: String?
        let effectiveAudioTrackIndex: Int64?
        let fileId: String
        let fileName: String?
        let fileSize: Int64
        let hdr: Bool
        let intro: Marker?
        let presentationGroupKey: String?
        let presentationKind: String?
        let presentationPartIndex: Int64?
        let presentationPartTotal: Int64?
        let resolution: String
        let subtitleTracks: [VersionSubtitleTrack]?
        let videoTracks: [VideoTrack]?
    }

    struct WatchMarker: Decodable {
        let startSeconds: Double
        let endSeconds: Double
    }

    /// A file's seek-bar previews: sprite sheets of thumbnails. Thumbnail
    /// i shows what plays from i*intervalMs to (i+1)*intervalMs and sits on
    /// sheet i / (tileColumns*tileRows), left to right and top to bottom.
    struct WatchTrickplay: Decodable {
        let fileId: String
        let intervalMs: Int64
        let thumbnailWidth: Int64
        let thumbnailHeight: Int64
        let tileColumns: Int64
        let tileRows: Int64
        let thumbnailCount: Int64
        let sheets: [WatchTrickplaySheet]
        let expiresAt: Date
    }

    struct WatchTrickplaySheet: Decodable {
        let index: Int64
        /// Carries its own authorization.
        @RequiredArtworkURL var url: String
    }

    struct WatchFileVersion: Decodable {
        let audioTracks: [AudioTrack]?
        let bitrate: Int64
        let chapters: [VersionChapter]?
        let codecAudio: String
        let codecVideo: String
        let container: String
        let credits: WatchMarker?
        let recap: WatchMarker?
        let durationSeconds: Int64
        var duration: Int64 { durationSeconds }
        let editionKey: String?
        let editionRaw: String?
        let effectiveAudioLanguage: String?
        let effectiveAudioTrackIndex: Int64?
        let fileId: String
        let fileName: String?
        let fileSize: Int64
        let hdr: Bool
        let intro: WatchMarker?
        /// Absent from servers that predate marker collections.
        let markerSegments: [PlaybackMarkerSegment]?
        let presentationGroupKey: String?
        let presentationKind: String?
        let presentationPartIndex: Int64?
        let presentationPartTotal: Int64?
        let resolution: String
        let subtitleTracks: [VersionSubtitleTrack]?
        let videoTracks: [VideoTrack]?
        /// Whether the server publishes seek-bar previews for this file.
        let trickplayAvailable: Bool?
    }

    struct WatchDetail: Decodable {
        let contentId: String
        let type: String
        let title: String
        let year: Int?
        let overview: String?
        let versions: [WatchFileVersion]
        let subtitles: [SubtitleInfo]
        let intro: WatchMarker?
        let credits: WatchMarker?
        let recap: WatchMarker?
        let userData: WatchRollup?
        let seriesId: String?
        let seriesTitle: String?
        let seasonNumber: Int?
        let episodeNumber: Int?
        /// An episode of a date-labeled series: "air_date", with the
        /// episode's `airDate`. Absent from older servers.
        let episodeLabels: String?
        let airDate: String?
        let effectiveSubtitleLanguage: String?
        let effectiveSubtitleMode: String?
        let effectiveShowForcedSubtitles: Bool?
        let effectiveSubtitleTrackSignature: WatchSubtitleSignature?
        /// Absent from servers that predate it.
        let playbackVariants: [WatchPlaybackVariant]?
    }

    struct WatchPlaybackVariant: Decodable {
        let variantId: String
        let editionRaw: String?
        let editionKey: String?
        let presentationKind: String?
        let presentationGroupKey: String?
        let partCount: Int64
        let totalDurationSeconds: Int64?
        let defaultFileId: String?
        let parts: [WatchPlaybackVariantPart]
    }

    struct WatchPlaybackVariantPart: Decodable {
        let partIndex: Int64
        let defaultFileId: String?
        let totalDurationSeconds: Int64?
        let versions: [WatchFileVersion]
    }

    struct ItemExtraInfo: Decodable {
        let contentId: String
        let durationSeconds: Int64?
        // Current embedded extras schema uses a numeric ID; distinct from FileVersion.
        let fileId: Int64?
        let kind: String
        let stillThumbhash: String?
        @ArtworkURL var stillUrl: String?
        let title: String?
    }

    struct ItemVideoInfo: Decodable {
        let isOfficial: Bool
        let kind: String
        let language: String?
        let name: String?
        let site: String
        let siteKey: String
    }

    struct Marker: Decodable {
        let end: Double
        let start: Double
    }

    struct PlaybackVariant: Decodable {
        let defaultFileId: String?
        let editionKey: String?
        let editionRaw: String?
        let partCount: Int64
        let parts: [PlaybackVariantPart]
        let presentationGroupKey: String?
        let presentationKind: String?
        let totalDuration: Int64?
        let variantId: String
    }

    struct PlaybackVariantPart: Decodable {
        let defaultFileId: String?
        let partIndex: Int64
        let totalDuration: Int64?
        let versions: [FileVersion]
    }

    struct SubtitleInfo: Decodable {
        let codec: String?
        let forced: Bool
        let language: String
        let source: String
        let title: String?
    }

    struct VersionChapter: Decodable {
        let endSeconds: Double
        let index: Int64
        let source: String
        let startSeconds: Double
        let thumbnailThumbhash: String?
        @ArtworkURL var thumbnailUrl: String?
        let title: String
    }

    struct VersionSubtitleTrack: Decodable {
        let codec: String?
        let `default`: Bool
        let embeddedTitle: String?
        let external: Bool
        let fileName: String?
        let forced: Bool
        let hearingImpaired: Bool
        let index: Int64?
        let language: String?
        let title: String?
    }

    struct VideoTrack: Decodable {
        let bitDepth: Int64?
        let bitrate: Int64?
        let codec: String?
        let colorPrimaries: String?
        let colorRange: String?
        let colorSpace: String?
        let colorTransfer: String?
        let dolbyVision: String?
        let frameRate: String?
        let hdr10Plus: Bool?
        let height: Int64?
        let interlaced: Bool?
        let level: Int64?
        let profile: String?
        let title: String?
        let videoRange: String?
        let videoRangeType: String?
        let width: Int64?
    }

    struct WatchRollup: Decodable {
        let durationSeconds: Double?
        let inProgressCount: Int64
        let isInProgress: Bool?
        let lastEditionKey: String?
        let lastFileId: String?
        let lastResolution: String?
        let played: Bool
        let positionSeconds: Double?
        let unplayedCount: Int64
        let watchedCount: Int64
    }

    struct WatchSubtitleSignature: Decodable {
        let codec: String?
        let forced: Bool
        let hearingImpaired: Bool
        let label: String?
        let language: String?
        let source: String?
    }

}

/// Hierarchy and people reads are finite collections, not catalog cursor pages.
struct APIv2CatalogReadCollection<Item: Decodable>: Decodable {
    let items: [Item]
    let page: APIv2Page?

    func completeItems() throws -> [Item] {
        guard page?.hasMore != true, page?.nextCursor?.isEmpty != false else {
            throw APIv2Error.incompleteCatalogRead
        }
        return items
    }
}

/// Viewer configuration projection; IDs remain strings on the wire.
struct APIv2UserLibrary: Decodable {
    let id: String
    let name: String
    let type: String
    let sortOrder: Int
    @ArtworkURL var posterUrl: String?
    /// `audiobook`, `ebook` or both, on a books library only.
    let bookFormats: [String]?
}

/// Complete Discover rows use the same flat catalog-card fields as section shelves.
struct APIv2DiscoverRow: Decodable {
    let type: String
    let title: String
    let items: [SectionItem]
    /// The catalog key and arguments for a title the server wrote, as on
    /// home sections; absent from older servers.
    let titleKey: String?
    let titleArgs: [String: String]?

    private enum CodingKeys: String, CodingKey {
        case type, title, items, titleKey, titleArgs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decode(String.self, forKey: .type)
        title = try c.decode(String.self, forKey: .title)
        items = try c.decode([SectionItem].self, forKey: .items)
        // Optional extras: a malformed key or argument map shows `title`
        // rather than failing the row.
        titleKey = (try? c.decodeIfPresent(String.self, forKey: .titleKey)) ?? nil
        titleArgs = (try? c.decodeIfPresent([String: String].self, forKey: .titleArgs)) ?? nil
    }
}

/// In-memory provenance for the existing library section consumers.
struct APIv2LibrarySectionsRead {
    let libraryId: Int
    let auth: CapturedOrdinaryRequestAuth
    let response: SectionsResponse
    var sections: [ResolvedSection] { response.sections }
}
