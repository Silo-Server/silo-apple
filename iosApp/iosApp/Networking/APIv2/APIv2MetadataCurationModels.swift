#if os(iOS)
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Field Locks

/// Server `MetadataField` enum values matching `internal/metadata/types.go`.
enum MetadataFieldLock: Int, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case name = 0
    case overview = 1
    case genres = 2
    case studios = 3
    case rating = 6
    case runtime = 7
    case tags = 8
    case contentRating = 9
    case images = 10
    case airSchedule = 11
    case releaseDates = 13
    case poster = 14
    case backdrop = 15
    case logo = 16
    case still = 17

    var id: Int { rawValue }

    /// Lockable field groups for a given item type, matching `EditMetadataDialog`.
    static func supportedLocks(for mediaType: String, individualImages: Bool = true) -> [MetadataFieldLock] {
        let images: [Self] = individualImages ? [.poster, .backdrop] : []
        switch MetadataCurationTarget.normalizedType(mediaType) {
        case "movie":
            return [.name, .overview, .contentRating, .runtime, .releaseDates, .rating, .genres, .studios, .tags, .images] + images + (individualImages ? [.logo] : [])
        case "series":
            return [.name, .overview, .contentRating, .releaseDates, .airSchedule, .rating, .genres, .studios, .tags, .images] + images + (individualImages ? [.logo] : [])
        case "season":
            return [.name, .overview, .releaseDates] + images
        case "episode":
            return [.name, .overview, .runtime, .releaseDates] + (individualImages ? [.still] : [])
        default:
            return []
        }
    }

    static func lock(forFieldKey field: String, mediaType: String) -> MetadataFieldLock? {
        switch MetadataCurationTarget.normalizedType(mediaType) {
        case "season":
            switch field {
            case "title": return .name
            case "overview": return .overview
            case "air_date": return .releaseDates
            default: return nil
            }
        case "episode":
            switch field {
            case "title": return .name
            case "overview": return .overview
            case "air_date": return .releaseDates
            case "runtime": return .runtime
            default: return nil
            }
        case "movie", "series":
            switch field {
            case "title", "sort_title", "original_title": return .name
            case "overview", "tagline": return .overview
            case "genres": return .genres
            case "studios", "networks": return .studios
            case "countries": return .tags
            case "rating_imdb", "rating_tmdb", "rating_rt_critic", "rating_rt_audience": return .rating
            case "runtime": return .runtime
            case "content_rating": return .contentRating
            case "air_time", "air_timezone": return .airSchedule
            case "year", "release_date", "first_air_date", "last_air_date": return .releaseDates
            default: return nil
            }
        default:
            return nil
        }
    }
}

// MARK: - Edit Metadata PATCH

struct AdminItemMetadataPatch: Encodable, Equatable, Sendable {
    var title: String?
    var sortTitle: String?
    var originalTitle: String?
    var overview: String?
    var tagline: String?
    var contentRating: String?
    var year: Int?
    var runtime: Int?
    var genres: [String]?
    var studios: [String]?
    var networks: [String]?
    var countries: [String]?
    var releaseDate: APIv2Patch<String> = .unchanged
    var firstAirDate: APIv2Patch<String> = .unchanged
    var lastAirDate: APIv2Patch<String> = .unchanged
    var airTime: APIv2Patch<String> = .unchanged
    var airTimezone: APIv2Patch<String> = .unchanged
    var airDate: APIv2Patch<String> = .unchanged
    var ratingImdb: APIv2Patch<Double> = .unchanged
    var ratingTmdb: APIv2Patch<Double> = .unchanged
    var ratingRtCritic: APIv2Patch<Int> = .unchanged
    var ratingRtAudience: APIv2Patch<Int> = .unchanged
    var imdbId: String?
    var tmdbId: String?
    var tvdbId: String?
    var seasonNumber: Int?
    var episodeNumber: Int?
    /// Replaces the whole lock list. Servers that report `lock_changes` take
    /// the single changes below instead, and refuse both in one request.
    var lockedFields: [Int]?
    var lockFields: [Int]?
    var unlockFields: [Int]?

    var isEmpty: Bool {
        title == nil && sortTitle == nil && originalTitle == nil &&
        overview == nil && tagline == nil && contentRating == nil &&
        year == nil && runtime == nil && genres == nil &&
        studios == nil && networks == nil && countries == nil &&
        !releaseDate.isChanged && !firstAirDate.isChanged && !lastAirDate.isChanged &&
        !airTime.isChanged && !airTimezone.isChanged && !airDate.isChanged &&
        !ratingImdb.isChanged && !ratingTmdb.isChanged &&
        !ratingRtCritic.isChanged && !ratingRtAudience.isChanged &&
        imdbId == nil && tmdbId == nil && tvdbId == nil &&
        seasonNumber == nil && episodeNumber == nil && lockedFields == nil &&
        lockFields == nil && unlockFields == nil
    }

    private enum CodingKeys: String, CodingKey {
        case title
        case sortTitle = "sort_title"
        case originalTitle = "original_title"
        case overview
        case tagline
        case contentRating = "content_rating"
        case year
        case runtime
        case genres
        case studios
        case networks
        case countries
        case releaseDate = "release_date"
        case firstAirDate = "first_air_date"
        case lastAirDate = "last_air_date"
        case airTime = "air_time"
        case airTimezone = "air_timezone"
        case airDate = "air_date"
        case ratingImdb = "rating_imdb"
        case ratingTmdb = "rating_tmdb"
        case ratingRtCritic = "rating_rt_critic"
        case ratingRtAudience = "rating_rt_audience"
        case imdbId = "imdb_id"
        case tmdbId = "tmdb_id"
        case tvdbId = "tvdb_id"
        case seasonNumber = "season_number"
        case episodeNumber = "episode_number"
        case lockedFields = "locked_fields"
        case lockFields = "lock_fields"
        case unlockFields = "unlock_fields"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(sortTitle, forKey: .sortTitle)
        try c.encodeIfPresent(originalTitle, forKey: .originalTitle)
        try c.encodeIfPresent(overview, forKey: .overview)
        try c.encodeIfPresent(tagline, forKey: .tagline)
        try c.encodeIfPresent(contentRating, forKey: .contentRating)
        try c.encodeIfPresent(year, forKey: .year)
        try c.encodeIfPresent(runtime, forKey: .runtime)
        try c.encodeIfPresent(genres, forKey: .genres)
        try c.encodeIfPresent(studios, forKey: .studios)
        try c.encodeIfPresent(networks, forKey: .networks)
        try c.encodeIfPresent(countries, forKey: .countries)
        try c.encodePatch(releaseDate, forKey: .releaseDate)
        try c.encodePatch(firstAirDate, forKey: .firstAirDate)
        try c.encodePatch(lastAirDate, forKey: .lastAirDate)
        try c.encodePatch(airTime, forKey: .airTime)
        try c.encodePatch(airTimezone, forKey: .airTimezone)
        try c.encodePatch(airDate, forKey: .airDate)
        try c.encodePatch(ratingImdb, forKey: .ratingImdb)
        try c.encodePatch(ratingTmdb, forKey: .ratingTmdb)
        try c.encodePatch(ratingRtCritic, forKey: .ratingRtCritic)
        try c.encodePatch(ratingRtAudience, forKey: .ratingRtAudience)
        try c.encodeIfPresent(imdbId, forKey: .imdbId)
        try c.encodeIfPresent(tmdbId, forKey: .tmdbId)
        try c.encodeIfPresent(tvdbId, forKey: .tvdbId)
        try c.encodeIfPresent(seasonNumber, forKey: .seasonNumber)
        try c.encodeIfPresent(episodeNumber, forKey: .episodeNumber)
        try c.encodeIfPresent(lockedFields, forKey: .lockedFields)
        try c.encodeIfPresent(lockFields, forKey: .lockFields)
        try c.encodeIfPresent(unlockFields, forKey: .unlockFields)
    }
}

// MARK: - Fix Match

struct AdminMatchHints: Decodable, Equatable, Sendable {
    let title: String
    let year: Int
    let providerIds: [String: String]
}

struct AdminMatchSearchRequest: Encodable, Equatable, Sendable {
    var title: String?
    var year: Int?
    var imdbId: String?
    var tmdbId: String?
    var tvdbId: String?
    var providerIds: [String: String]?
    var libraryId: String?
    var limit: Int = 500
}

struct AdminMatchCandidate: Decodable, Equatable, Hashable, Sendable, Identifiable {
    let title: String
    let originalTitle: String?
    let matchedTitle: String?
    let titleIsFallback: Bool?
    let titleLanguage: String?
    let year: Int
    let contentType: String
    let overview: String?
    @ArtworkURL var imageUrl: String?
    let matchScore: Double?
    let matchReasons: [String]?
    let sources: [String]
    let agreementHints: [String]?
    let providerIds: [String: String]

    var id: String {
        let keys = providerIds.keys.sorted().map { "\($0)=\(providerIds[$0] ?? "")" }.joined(separator: "&")
        return "\(contentType):\(title):\(year):\(keys)"
    }

    var displayTitle: String {
        if titleIsFallback == true, let matchedTitle, !matchedTitle.isEmpty, matchedTitle != title {
            return matchedTitle
        }
        return title
    }

    var secondaryTitle: String? {
        if titleIsFallback == true, let matchedTitle, !matchedTitle.isEmpty, matchedTitle != title {
            return title
        }
        if let originalTitle, !originalTitle.isEmpty, originalTitle != title {
            return originalTitle
        }
        if let matchedTitle, !matchedTitle.isEmpty, matchedTitle != title, matchedTitle != originalTitle {
            return matchedTitle
        }
        return nil
    }

    /// Formats `matchScore` (already on a 0...100 server scale) as a rounded percentage badge.
    var formattedMatchScore: String? {
        guard let score = matchScore, score.isFinite else { return nil }
        return LocaleFormat.percent(Int(min(100, max(0, score)).rounded()))
    }

    /// Converts snake_case server reason tokens (`exact_title`, `provider_sources`)
    /// into readable labels.
    var formattedMatchReasons: [String] {
        (matchReasons ?? [])
            .map { raw in
                raw.split(separator: "_")
                    .map { word in
                        let lower = word.lowercased()
                        switch lower {
                        case "id": return "ID"
                        case "imdb": return "IMDb"
                        case "tmdb": return "TMDB"
                        case "tvdb": return "TVDB"
                        default: return lower.capitalized
                        }
                    }
                    .joined(separator: " ")
            }
            .filter { !$0.isEmpty }
    }
}

struct AdminMatchSearchResponse: Decodable, Equatable, Sendable {
    let candidates: [AdminMatchCandidate]
    let truncated: Bool
}

struct AdminMatchApplyRequest: Encodable, Equatable, Sendable {
    let providerIds: [String: String]
    var libraryId: String?
}

struct AdminMatchApplyResponse: Decodable, Equatable, Sendable {
    let contentId: String
    let updated: Bool
}

// MARK: - Smart Query Detection for Fix Match

struct DetectedMatchQuery: Equatable, Sendable {
    var title: String?
    var imdbId: String?
    var tmdbId: String?
    var tvdbId: String?

    /// Parses a free-form search string so pasting `tt15239678`, an IMDb URL,
    /// a TMDB URL, or a TVDB URL directly into the search bar routes straight
    /// to external ID lookup without opening the ID disclosure.
    static func parse(_ raw: String) -> DetectedMatchQuery {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return DetectedMatchQuery() }

        let lower = trimmed.lowercased()
        if lower.wholeMatch(of: /tt[0-9]{5,10}/) != nil {
            return DetectedMatchQuery(imdbId: lower)
        }
        guard let url = URLComponents(string: lower.contains("://") ? lower : "https://" + lower),
              let host = url.host else { return DetectedMatchQuery(title: trimmed) }
        func matches(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if matches("imdb.com"), let id = url.path.firstMatch(of: #/\btt[0-9]{5,10}\b/#) {
            return DetectedMatchQuery(imdbId: String(id.output))
        }
        if matches("themoviedb.org"), let id = url.path.firstMatch(of: #//(?:movie|tv)/([0-9]+)\b/#) {
            return DetectedMatchQuery(tmdbId: String(id.1))
        }
        if matches("thetvdb.com") {
            if let id = url.path.firstMatch(of: #//(?:series|movies)/([0-9]+)\b/#) {
                return DetectedMatchQuery(tvdbId: String(id.1))
            }
            if let id = url.queryItems?.first(where: { $0.name == "id" })?.value,
               id.wholeMatch(of: /[0-9]+/) != nil { return DetectedMatchQuery(tvdbId: id) }
        }
        return DetectedMatchQuery(title: trimmed)
    }
}

// MARK: - Artwork / Images

enum MetadataImageSlot: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case poster
    case backdrop
    case logo
    case still

    var id: String { rawValue }

    /// Seasons support posters and backdrops; the server rejects logos for them.
    static func slots(forMediaType type: String) -> [MetadataImageSlot] {
        switch MetadataCurationTarget.normalizedType(type) {
        case "episode": return [.still]
        case "season":
            return [.poster, .backdrop]
        case "movie", "series":
            return [.poster, .backdrop, .logo]
        default:
            return []
        }
    }

    var aspectRatio: Double {
        switch self {
        case .poster: return 2.0 / 3.0
        case .backdrop, .logo, .still: return 16.0 / 9.0
        }
    }
}

struct AdminItemImage: Decodable, Equatable, Hashable, Sendable, Identifiable {
    let type: String
    @ArtworkURL var url: String?
    let originalUrl: String
    let providerId: String
    let language: String
    let width: Int
    let height: Int
    let rating: Double

    var id: String { "\(type):\(providerId):\(originalUrl)" }

    var isUploaded: Bool { originalUrl.hasPrefix("upload://") }

    var isTextless: Bool {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty || trimmed == "xx"
    }

    var resolutionText: String? {
        guard width > 0, height > 0 else { return nil }
        return "\(width) × \(height)"
    }

    var displayProvider: String { providerId.uppercased() }
}

struct AdminCurrentImages: Decodable, Equatable, Sendable {
    let posterUrl: String?
    let backdropUrl: String?
    let logoUrl: String?

    var stillUrl: String? = nil

    func storedPath(for slot: MetadataImageSlot) -> String? {
        switch slot {
        case .poster: return posterUrl
        case .backdrop: return backdropUrl
        case .logo: return logoUrl
        case .still: return stillUrl
        }
    }
}

struct AdminImagesPageWire: Decodable, Sendable {
    let items: [AdminItemImage]
    let current: AdminCurrentImages
    let page: APIv2Page
    let providerErrors: [String: String]?
}

struct AdminItemImagesResponse: Equatable, Sendable {
    let images: [AdminItemImage]
    let current: AdminCurrentImages
    let providerErrors: [String: String]
}

struct AdminImageApplyRequest: Encodable, Equatable, Sendable {
    let originalUrl: String
    let type: String
    let providerId: String?
}

struct AdminImageApplyResponse: Decodable, Equatable, Sendable {
    let contentId: String
    @ArtworkURL var imageUrl: String?
    let revision: String?
    let storedPath: String
    let thumbhash: String
}

// MARK: - On-Device Image Upload Validation

struct ValidatedUploadImage: Equatable, Sendable {
    let data: Data
    let mimeType: String
    let fileExtension: String
}

enum ImageUploadValidationError: LocalizedError, Equatable, Sendable {
    case empty
    case tooLarge(maxBytes: Int)
    case unsupportedFormat

    var errorDescription: String? {
        switch self {
        case .empty:
            return AppLanguage.string(.curationEmptyImage)
        case .tooLarge:
            return AppLanguage.string(.curationTooLarge)
        case .unsupportedFormat:
            return AppLanguage.string(.curationInvalidImage)
        }
    }
}

enum ImageUploadValidator {
    static let maxBytes = 10 * 1024 * 1024

    static func read(_ url: URL) throws -> ValidatedUploadImage {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while data.count <= maxBytes, let chunk = try file.read(upToCount: min(65536, maxBytes + 1 - data.count)),
              !chunk.isEmpty {
            try Task.checkCancellation()
            data.append(chunk)
        }
        return try validate(data)
    }

    static func validate(_ data: Data) throws -> ValidatedUploadImage {
        guard !data.isEmpty else { throw ImageUploadValidationError.empty }
        guard data.count <= maxBytes else { throw ImageUploadValidationError.tooLarge(maxBytes: maxBytes) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else {
            throw ImageUploadValidationError.unsupportedFormat
        }
        if [.jpeg, .png, .webP].contains(type), let mime = type.preferredMIMEType, let ext = type.preferredFilenameExtension {
            return ValidatedUploadImage(data: data, mimeType: mime, fileExtension: type == .jpeg ? "jpg" : ext)
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 4096]
        let bytes = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ImageUploadValidationError.unsupportedFormat
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ImageUploadValidationError.unsupportedFormat }
        return try validate(bytes as Data)
    }
}

struct MetadataCatalogCapabilities: Decodable, Sendable {
    let itemMetadataReset: Bool?
    let imageSlotLocks: Bool?
    let episodeStills: Bool?
    let lockChanges: Bool?
}

// MARK: - Refresh Metadata & Jobs

enum MetadataRefreshMode: String, Codable, Hashable, Sendable {
    case quick
    case complete
    case reset
}

struct AdminRefreshItemMetadataRequest: Encodable, Sendable {
    let mode: MetadataRefreshMode
    let libraryId: String?
}

struct AdminTaskJobItemResult: Decodable, Equatable, Sendable {
    let requestedContentId: String?
    let refreshContentId: String?
    let detailContentId: String?
    let matchedFiles: Int?
    let newFiles: Int?
    let artworkCacheIncomplete: Bool?
}

struct AdminTaskJobFailure: Decodable, Equatable, Sendable {
    let type: String?
    let title: String?
    let detail: String?
    let retryable: Bool?

    var displayMessage: String? {
        if let detail, !detail.isEmpty { return detail }
        if let title, !title.isEmpty { return title }
        return nil
    }
}

struct AdminTaskJob: Decodable, Equatable, Sendable {
    let id: String
    let kind: String
    let state: String
    let terminal: Bool
    var retryAfter: TimeInterval? = nil
    let itemResult: AdminTaskJobItemResult?
    let failure: AdminTaskJobFailure?

    var isTerminal: Bool {
        if terminal { return true }
        switch state {
        case "completed", "succeeded", "failed", "canceled", "cancelled", "interrupted":
            return true
        default:
            return false
        }
    }

    var isSuccess: Bool {
        state == "completed" || state == "succeeded"
    }
}

// MARK: - Item Files (for Multi-Library Match Scoping)

struct AdminItemFile: Decodable, Equatable, Sendable, Identifiable {
    let id: String
    let libraryId: String
    let filePath: String
    let observedRootPath: String
    let seasonNumber: Int?
    let episodeNumber: Int?
}

struct AdminItemFilesPageWire: Decodable, Sendable {
    let items: [AdminItemFile]
    let page: APIv2Page?
}

// MARK: - Admin Metadata AI Translation

struct AdminTranslateMetadataRequest: Encodable, Sendable {
    let targetLanguage: String
    let includeChildren: Bool
    let force: Bool
}

struct AdminMetadataTranslationJobsResponse: Decodable, Sendable {
    let jobs: [APIv2MetadataTranslationJob]
}
#endif
