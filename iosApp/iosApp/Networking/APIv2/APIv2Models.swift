import Foundation

// MARK: - API v2 wire models
//
// Handwritten, lenient models for the `/api/v2` pilot operations. They are
// decoded with the production `HTTPClient.makeJSONDecoder()` (snake_case key
// conversion plus the RFC 3339 date strategy, which accepts the UTC
// millisecond instants v2 emits) and never share a type with the v1 models:
// v2 is a separate contract, so a v1 struct must not quietly become the shape
// a v2 response is read through.
//
// Forward compatibility: unknown object members are ignored by `Codable`, and
// every string enum keeps an `unknown(String)` case so a value added by a
// newer server decodes instead of failing the whole response.

/// A closed string enum on the wire that stays open on the client.
protocol APIv2StringEnum: Codable, Hashable, Sendable {
    static var known: [String: Self] { get }
    static func unknown(_ wireValue: String) -> Self
    var wireValue: String { get }
}

extension APIv2StringEnum {
    init(wireValue: String) {
        self = Self.known[wireValue] ?? Self.unknown(wireValue)
    }

    init(from decoder: Decoder) throws {
        self.init(wireValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireValue)
    }
}

// MARK: System

/// `GET /api/v2/system/info` — the contract identity the probe requires.
struct APIv2SystemInfo: Decodable, Hashable, Sendable {
    let serverVersion: String
    let apiMajor: Int
    let contractDigest: String
    let links: APIv2SystemInfoLinks
}

struct APIv2SystemInfoLinks: Decodable, Hashable, Sendable {
    let openapi: String
    let capabilities: String
}

/// `GET /api/v2/system/setup`.
struct APIv2SetupStatus: Decodable, Hashable, Sendable {
    let needsSetup: Bool
}

// MARK: Account

enum APIv2AccountRole: APIv2StringEnum {
    case admin
    case user
    case unknown(String)

    static let known: [String: Self] = ["admin": .admin, "user": .user]

    var wireValue: String {
        switch self {
        case .admin: return "admin"
        case .user: return "user"
        case .unknown(let value): return value
        }
    }
}

/// `GET /api/v2/account/me`.
struct APIv2Account: Decodable, Hashable, Sendable {
    let id: String
    let username: String
    let email: String?
    let role: APIv2AccountRole
    let permissions: [String]?
    let downloadAllowed: Bool
    /// Present only while an administrator impersonates this account.
    let impersonation: APIv2Impersonation?
    /// The account holds a temporary password an administrator set. Read
    /// from the account, not the session: right after the change it is
    /// false while the access token still carries the restriction. Absent
    /// from servers that predate it.
    var passwordChangeRequired: Bool? = nil
}

struct APIv2Impersonation: Decodable, Hashable, Sendable {
    let active: Bool
    let impersonatorUserId: String
    let impersonatorUsername: String
}

// MARK: Progress

/// `GET /api/v2/progress` — one page of the profile's watch progress.
struct APIv2ProgressPage: Decodable, Hashable, Sendable {
    let items: [APIv2ProgressEntry]
    let page: APIv2Page
}

struct APIv2ProgressEntry: Decodable, Hashable, Sendable {
    let mediaItemId: String
    let positionSeconds: Double
    let durationSeconds: Double
    let completed: Bool
    let updatedAt: Date
}

/// Cursor pagination envelope. `nextCursor` is opaque and only present while
/// `hasMore` is true.
struct APIv2Page: Decodable, Hashable, Sendable {
    let nextCursor: String?
    let hasMore: Bool
}

// MARK: Profiles

enum APIv2AvatarSource: APIv2StringEnum {
    case none
    case preset
    case upload
    case unknown(String)

    static let known: [String: Self] = ["none": .none, "preset": .preset, "upload": .upload]

    var wireValue: String {
        switch self {
        case .none: return "none"
        case .preset: return "preset"
        case .upload: return "upload"
        case .unknown(let value): return value
        }
    }
}

enum APIv2QualityPreference: APIv2StringEnum {
    case auto
    case unknown(String)

    /// The deprecated "original" reads as Auto, which already plays the
    /// original file whenever the device can, so it is never sent back.
    static let known: [String: Self] = ["auto": .auto, "original": .auto]

    var wireValue: String {
        switch self {
        case .auto: return "auto"
        case .unknown(let value): return value
        }
    }
}

enum APIv2SubtitleMode: APIv2StringEnum {
    case auto
    case always
    case off
    case unknown(String)

    static let known: [String: Self] = ["auto": .auto, "always": .always, "off": .off]

    var wireValue: String {
        switch self {
        case .auto: return "auto"
        case .always: return "always"
        case .off: return "off"
        case .unknown(let value): return value
        }
    }
}

enum APIv2PlaybackQuality: APIv2StringEnum {
    case p1080
    case p2160
    case unknown(String)

    static let known: [String: Self] = ["1080p": .p1080, "2160p": .p2160]

    var wireValue: String {
        switch self {
        case .p1080: return "1080p"
        case .p2160: return "2160p"
        case .unknown(let value): return value
        }
    }
}

/// A household profile (`GET /api/v2/profiles` rows, `PATCH` response).
///
/// Every string member is always emitted; the empty string means "unset".
/// `avatarUrl` is the one member the server omits when there is nothing to
/// fetch. Most members the app never reads are optional, so their absence
/// cannot fail a profile list.
struct APIv2Profile: Decodable, Hashable, Sendable {
    let id: String
    let name: String
    let avatar: String
    @ArtworkURL var avatarUrl: String?
    let avatarSource: APIv2AvatarSource?
    let hasPin: Bool
    let isChild: Bool
    let isPrimary: Bool
    let maxContentRating: String?
    let maxAdvisoryAge: Int?
    let requireAdvisoryAge: Bool?
    let maxPlaybackQuality: String?
    let libraryRestrictionsEnabled: Bool?
    let preferredMetadataLanguage: String
    let subtitleLanguage: String
    let subtitleMode: String
    let showForcedSubtitles: Bool
    let allowedLibraryIds: [String]?
    /// False only when a household manager blocked this profile from
    /// requests and request discovery. Absent on a server that predates the
    /// switch, which means allowed.
    let requestsAllowed: Bool?
    let createdAt: Date?
    let updatedAt: Date
}

/// `GET /api/v2/profiles` response. Besides the rows, the envelope reports
/// which optional profile members this server accepts; the profile writes
/// reject unknown members, so a client sends one only when it is reported.
struct APIv2ProfileCollection: Decodable {
    let items: [APIv2Profile]
    let page: APIv2Page?
    /// The server accepts and enforces `requests_allowed`. Absent on a server
    /// that predates the per-profile requests switch.
    let requestsAllowedSupported: Bool?
    let farmAvatarsSupported: Bool?
    let avatarUploadEnabled: Bool?
    let maxAdvisoryAgeSupported: Bool?
    let requireAdvisoryAgeSupported: Bool?
    /// How many profiles the account may have. Absent on a remote-playback
    /// handoff session, when the server could not read the limit, and on a
    /// server that predates it.
    let maxProfiles: Int?

    func completeItems() throws -> [APIv2Profile] {
        try APIv2CatalogReadCollection(items: items, page: page).completeItems()
    }
}

/// A PATCH member that distinguishes "leave unchanged" (omitted) from
/// "clear" (JSON `null`) from "set" (a value).
enum APIv2Patch<Value: Encodable & Sendable>: Sendable {
    case unchanged
    case clear
    case set(Value)
}

/// `PATCH /api/v2/profiles/{id}` request body. Omitted members are unchanged.
/// Only the `APIv2Patch` members accept `null` (which clears them); the server
/// answers 422 `invalid_type` for `null` on any other member, so those are
/// plain optionals that cannot encode `null` at all.
struct APIv2ProfilePatch: Encodable, Sendable, Equatable {
    var name: String?
    var avatar: APIv2Patch<String> = .unchanged
    var pin: APIv2Patch<String> = .unchanged
    var isChild: Bool?
    var maxContentRating: APIv2Patch<String> = .unchanged
    var maxAdvisoryAge: APIv2Patch<Int> = .unchanged
    var requireAdvisoryAge: Bool?
    var requestsAllowed: Bool?
    var qualityPreference: APIv2QualityPreference?
    var language: APIv2Patch<String> = .unchanged
    var preferredMetadataLanguage: APIv2Patch<String> = .unchanged
    var subtitleLanguage: APIv2Patch<String> = .unchanged
    var subtitleMode: APIv2SubtitleMode?
    var autoSkipIntro: Bool?
    var autoSkipCredits: Bool?
    var autoSkipRecap: Bool?
    var autoPlayNextPreview: Bool?
    var showForcedSubtitles: Bool?
    var libraryRestrictionsEnabled: Bool?
    var allowedLibraryIds: [String]?
    var maxPlaybackQuality: APIv2Patch<APIv2PlaybackQuality> = .unchanged

    init() {}

    // Wire keys are spelled out so the body is correct under any key strategy:
    // `.convertToSnakeCase` leaves an already-snake_case key untouched.
    private enum CodingKeys: String, CodingKey {
        case name
        case avatar
        case pin
        case isChild = "is_child"
        case maxContentRating = "max_content_rating"
        case maxAdvisoryAge = "max_advisory_age"
        case requireAdvisoryAge = "require_advisory_age"
        case requestsAllowed = "requests_allowed"
        case qualityPreference = "quality_preference"
        case language
        case preferredMetadataLanguage = "preferred_metadata_language"
        case subtitleLanguage = "subtitle_language"
        case subtitleMode = "subtitle_mode"
        case autoSkipIntro = "auto_skip_intro"
        case autoSkipCredits = "auto_skip_credits"
        case autoSkipRecap = "auto_skip_recap"
        case autoPlayNextPreview = "auto_play_next_preview"
        case showForcedSubtitles = "show_forced_subtitles"
        case libraryRestrictionsEnabled = "library_restrictions_enabled"
        case allowedLibraryIds = "allowed_library_ids"
        case maxPlaybackQuality = "max_playback_quality"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodePatch(avatar, forKey: .avatar)
        try container.encodePatch(pin, forKey: .pin)
        try container.encodeIfPresent(isChild, forKey: .isChild)
        try container.encodePatch(maxContentRating, forKey: .maxContentRating)
        try container.encodePatch(maxAdvisoryAge, forKey: .maxAdvisoryAge)
        try container.encodeIfPresent(requireAdvisoryAge, forKey: .requireAdvisoryAge)
        try container.encodeIfPresent(requestsAllowed, forKey: .requestsAllowed)
        try container.encodeIfPresent(qualityPreference, forKey: .qualityPreference)
        try container.encodePatch(language, forKey: .language)
        try container.encodePatch(preferredMetadataLanguage, forKey: .preferredMetadataLanguage)
        try container.encodePatch(subtitleLanguage, forKey: .subtitleLanguage)
        try container.encodeIfPresent(subtitleMode, forKey: .subtitleMode)
        try container.encodeIfPresent(autoSkipIntro, forKey: .autoSkipIntro)
        try container.encodeIfPresent(autoSkipCredits, forKey: .autoSkipCredits)
        try container.encodeIfPresent(autoSkipRecap, forKey: .autoSkipRecap)
        try container.encodeIfPresent(autoPlayNextPreview, forKey: .autoPlayNextPreview)
        try container.encodeIfPresent(showForcedSubtitles, forKey: .showForcedSubtitles)
        try container.encodeIfPresent(libraryRestrictionsEnabled, forKey: .libraryRestrictionsEnabled)
        try container.encodeIfPresent(allowedLibraryIds, forKey: .allowedLibraryIds)
        try container.encodePatch(maxPlaybackQuality, forKey: .maxPlaybackQuality)
    }
}

extension APIv2Patch: Equatable where Value: Equatable {}

extension APIv2Patch {
    var isChanged: Bool {
        if case .unchanged = self { return false }
        return true
    }
}

extension KeyedEncodingContainer {
    mutating func encodePatch<Value: Encodable>(
        _ patch: APIv2Patch<Value>,
        forKey key: Key
    ) throws {
        switch patch {
        case .unchanged:
            break
        case .clear:
            try encodeNil(forKey: key)
        case .set(let value):
            try encode(value, forKey: key)
        }
    }
}

// MARK: Problem

/// RFC 9457 problem details, `application/problem+json`, for every v2 error.
struct APIv2Problem: Decodable, Hashable, Sendable {
    let type: String
    let title: String
    let status: Int
    let detail: String
    let instance: String?
    let errors: [APIv2ProblemError]?
    /// Set by some problems to say which of several causes it was, such as
    /// `playback_session_ended`.
    var reason: String? = nil
    /// The second step the server asks for, on `second_factor_required` and
    /// `recent_second_factor_required`.
    var secondFactor: APIv2SecondFactorChallenge? = nil
    /// Seconds from the answer's `Retry-After`, where the caller reads it.
    var retryAfter: TimeInterval? = nil

    private enum CodingKeys: String, CodingKey {
        case type, title, status, detail, instance, errors, reason, secondFactor
    }

    /// The stable problem identifier: the final segment of `type`
    /// (`.../problems/validation_failed` → `validation_failed`).
    var identifier: String {
        type.split(separator: "/").last.map(String.init) ?? type
    }

    /// Whether the server refused the request because it doesn't know the
    /// member at `location` (`body.nearby`).
    func refusesUnknownField(_ location: String) -> Bool {
        status == 422 && errors?.contains { $0.location == location && $0.code == "unknown_field" } == true
    }

    /// The server's `text` for this problem in the language on screen (D33).
    /// English shows `text` as sent. Another language shows `field`'s
    /// `error.field.<code>` (the first field error unless the caller shows
    /// another), then `error.<identifier>`, when the catalog translates it,
    /// else `text`.
    func localized(
        _ text: String,
        field: APIv2ProblemError? = nil,
        language: String = AppLanguage.displayedLanguage
    ) -> String {
        let byType = AppLanguage.serverText(text, key: "error.\(identifier)", language: language)
        let fieldCode = (field ?? errors?.first)?.code
        return AppLanguage.serverText(byType, key: fieldCode.map { "error.field.\($0)" }, language: language)
    }
}

struct APIv2ProblemError: Decodable, Hashable, Sendable {
    let location: String
    let code: String
    let detail: String
}

struct APIv2ProfileCreate: Encodable {
    let name: String
    let avatar: String?
    let pin: String?
    let isChild: Bool?
    let maxContentRating: String?
    let libraryRestrictionsEnabled: Bool
    let allowedLibraryIds: [String]
    /// Sent only to a server that reports `requests_allowed_supported`;
    /// omitted means allowed.
    let requestsAllowed: Bool?
}

extension APIv2Profile {
    var asUserProfile: UserProfile {
        UserProfile(id: id, name: name, avatarEmoji: avatar.isEmpty ? nil : avatar,
            avatarImageUrl: avatarUrl, hasPin: hasPin, isChild: isChild, isPrimary: isPrimary,
            subtitleLanguage: subtitleLanguage, subtitleMode: subtitleMode,
            showForcedSubtitles: showForcedSubtitles, preferredMetadataLanguage: preferredMetadataLanguage)
    }
}

extension UpdateProfileBody {
    /// The v2 PATCH body. Only set members are sent; string enums pass through
    /// unchanged so an unsupported value is rejected by the server's
    /// validation rather than silently rewritten here. The legacy `""`
    /// "inherit" sentinel on the language members becomes the v2 clearing
    /// form (JSON `null`): v2 reads `""` as a value, not as "no preference".
    var asAPIv2Patch: APIv2ProfilePatch {
        var patch = APIv2ProfilePatch()
        patch.qualityPreference = qualityPreference.map(APIv2QualityPreference.init(wireValue:))
        if let subtitleLanguage { patch.subtitleLanguage = Self.languagePatch(subtitleLanguage) }
        patch.subtitleMode = subtitleMode.map(APIv2SubtitleMode.init(wireValue:))
        if let preferredMetadataLanguage {
            patch.preferredMetadataLanguage = Self.languagePatch(preferredMetadataLanguage)
        }
        patch.autoSkipIntro = autoSkipIntro
        patch.autoSkipCredits = autoSkipCredits
        return patch
    }

    /// `""` is the legacy "inherit" sentinel for a language member; on v2 that
    /// intent is expressed by clearing the member.
    private static func languagePatch(_ value: String) -> APIv2Patch<String> {
        value.isEmpty ? .clear : .set(value)
    }
}
