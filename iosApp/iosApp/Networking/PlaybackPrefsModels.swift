//  Wire types for the user's playback preferences. The server stores
//  these at three precedence levels: per-series (highest), per-library,
//  and profile default (lowest). The cascade is resolved server-side
//  and surfaced via the `effective_*` fields on `WatchDetail`, so the
//  client writes per-series overrides from the player and profile defaults
//  through the settings APIs.
//

import Foundation

// MARK: - Track signatures

/// Identifier used to re-locate the same subtitle track across episodes
/// in a series when the FFmpeg stream index shifts. Server tries an
/// exact signature match first, falls back to language match.
struct SubtitleTrackSignature: Codable, Hashable, Sendable {
    let source: String?           // "embedded", "external", "downloaded"
    let language: String?         // ISO 639-1 / -2
    let codec: String?            // "subrip", "ass", "pgs", …
    let label: String?
    let forced: Bool
    let hearingImpaired: Bool

    init(
        source: String? = nil,
        language: String? = nil,
        codec: String? = nil,
        label: String? = nil,
        forced: Bool = false,
        hearingImpaired: Bool = false
    ) {
        self.source = source
        self.language = language
        self.codec = codec
        self.label = label
        self.forced = forced
        self.hearingImpaired = hearingImpaired
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decodeIfPresent(String.self, forKey: .source)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        codec = try c.decodeIfPresent(String.self, forKey: .codec)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        forced = try c.decodeIfPresent(Bool.self, forKey: .forced) ?? false
        hearingImpaired = try c.decodeIfPresent(Bool.self, forKey: .hearingImpaired) ?? false
    }
}

/// Audio counterpart to `SubtitleTrackSignature`. Layout + channels let
/// the server prefer "5.1 English Atmos" over "stereo English commentary"
/// across episodes.
struct AudioTrackSignature: Codable, Hashable, Sendable {
    let language: String?
    let title: String?
    let embeddedTitle: String?
    let codec: String?
    let layout: String?
    let channels: Int?
    let isDefault: Bool

    init(
        language: String? = nil,
        title: String? = nil,
        embeddedTitle: String? = nil,
        codec: String? = nil,
        layout: String? = nil,
        channels: Int? = nil,
        isDefault: Bool = false
    ) {
        self.language = language
        self.title = title
        self.embeddedTitle = embeddedTitle
        self.codec = codec
        self.layout = layout
        self.channels = channels
        self.isDefault = isDefault
    }

    // The v2 coders convert `embeddedTitle` to and from `embedded_title`.
    enum CodingKeys: String, CodingKey {
        case language, title, embeddedTitle, codec, layout, channels
        case isDefault = "default"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        embeddedTitle = try c.decodeIfPresent(String.self, forKey: .embeddedTitle)
        codec = try c.decodeIfPresent(String.self, forKey: .codec)
        layout = try c.decodeIfPresent(String.self, forKey: .layout)
        channels = try c.decodeIfPresent(Int.self, forKey: .channels)
        isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
    }
}

// MARK: - Settings UI constants

extension SettingPresentationMetadata {
    /// A setting's "not set" label from the manifest, in the language on
    /// screen (`settingsManifest.<key>.unsetLabel`), else the manifest's
    /// English, else `fallback` for a manifest without one.
    static func unsetLabel(
        for key: SettingKey,
        fallback: String,
        language: String = AppLanguage.displayedLanguage
    ) -> String {
        AppLanguage.serverText(
            definitions[key]?.unsetLabel ?? fallback,
            key: "settingsManifest.\(key.rawValue).unsetLabel",
            language: language
        )
    }

    /// The audio language picker's unset row. From manifest revision 33 an
    /// unset audio language plays each title in its original language, so
    /// the row reads "Original language" and stands for `x-silo-original`
    /// too.
    static func audioLanguageUnsetLabel(language: String = AppLanguage.displayedLanguage) -> String {
        unsetLabel(for: .playbackAudioLanguage, fallback: "Original language", language: language)
    }
}

/// Sentinel used by the library-prefs editor to mean "no override —
/// fall through to the profile / global default". Mirrors the web
/// frontend's `INHERIT_VALUE` so the same vocabulary works everywhere.
enum PlaybackPrefSentinel {
    static let inherit = "__inherit__"
    static let none = "__none__"
    /// Private-use BCP-47 tag used by the settings contract. Keep accepting
    /// the legacy spelling when reading older local settings.
    static let originalLanguage = "x-silo-original"

    /// Whether `value` is the original-language sentinel, in the contract's
    /// spelling or the legacy `original`. Neither names a language a player
    /// can match: only the server knows a title's original language.
    static func isOriginalLanguage(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.caseInsensitiveCompare(originalLanguage) == .orderedSame
            || trimmed.caseInsensitiveCompare("original") == .orderedSame
    }

    /// `value` with either sentinel spelling written as the contract's.
    static func canonical(_ value: String) -> String {
        isOriginalLanguage(value) ? originalLanguage : value
    }
}

/// One language row in a settings picker. Values come from the generated
/// contract catalog, deployment-observed suggestions, and the current stored
/// value. Labels are localized by Foundation, in the app's language, rather
/// than shipped as a second English-only registry.
struct PlaybackLanguageOption: Identifiable, Hashable {
    let code: String
    let label: String
    var id: String { code }

    /// Built on each read, so the labels follow the app's language.
    static var all: [PlaybackLanguageOption] { options(for: .playbackSubtitleLanguage) }

    /// ISO 639-2/B spellings whose terminology form differs. Foundation
    /// canonicalizes most of these through CLDR, but not every supported
    /// spelling (notably `mao`), so keep the stable ISO aliases explicit.
    private static let bibliographicAliases: [String: String] = [
        "alb": "sq", "arm": "hy", "baq": "eu", "bur": "my",
        "chi": "zh", "cze": "cs", "dut": "nl", "fre": "fr",
        "geo": "ka", "ger": "de", "gre": "el", "ice": "is",
        "mac": "mk", "mao": "mi", "may": "ms", "per": "fa",
        "rum": "ro", "slo": "sk", "tib": "bo", "wel": "cy",
    ]

    static func options(
        for key: SettingKey,
        currentValue: String? = nil,
        runtimeValues: [String] = []
    ) -> [PlaybackLanguageOption] {
        var values: [String] = []
        var indexByIdentity: [String: Int] = [:]

        func add(_ rawValue: String, replacingAlias: Bool) {
            let value = PlaybackPrefSentinel.canonical(rawValue.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !value.isEmpty,
                  value != PlaybackPrefSentinel.none,
                  value != PlaybackPrefSentinel.inherit else { return }
            // The audio picker's unset row is "Original language", so the
            // sentinel is that row rather than a second one beside it. The
            // metadata language picker keeps it as a row of its own.
            if key == .playbackAudioLanguage, value == PlaybackPrefSentinel.originalLanguage { return }
            let identity = languageIdentity(value)
            if let index = indexByIdentity[identity] {
                if replacingAlias { values[index] = value }
                return
            }
            indexByIdentity[identity] = values.count
            values.append(value)
        }

        SettingPresentationMetadata.suggestedValues(for: key).forEach {
            add($0, replacingAlias: false)
        }
        runtimeValues.forEach { add($0, replacingAlias: false) }
        if let currentValue { add(currentValue, replacingAlias: true) }

        return values.map { .init(code: $0, label: label(forCode: $0)) }
    }

    static func label(forCode code: String, locale: Locale = AppLanguage.formattingLocale) -> String {
        // The audio picker shows the sentinel as its unset row, so this only
        // names it for other settings, such as the metadata language picker.
        if PlaybackPrefSentinel.isOriginalLanguage(code) {
            return AppLanguage.string(.subtitleSearchOriginalLanguage, locale: locale)
        }
        let identifier = code.replacingOccurrences(of: "_", with: "-")
        let primary = identifier.split(separator: "-").first.map(String.init) ?? identifier
        return (locale.localizedString(forIdentifier: identifier) ?? locale.localizedString(forLanguageCode: primary))
            .map { LocaleFormat.capitalizedName($0, locale: locale) }
            ?? code.uppercased()
    }

    static func languageIdentity(_ value: String) -> String {
        // The legacy `original` spelling and the BCP-47 sentinel are one row.
        if PlaybackPrefSentinel.isOriginalLanguage(value) {
            return PlaybackPrefSentinel.originalLanguage
        }
        let normalized = value.replacingOccurrences(of: "_", with: "-")
        var components = normalized.split(separator: "-").map(String.init)
        guard let language = components.first else { return normalized.lowercased() }
        let languageCode = Locale(identifier: language).language.languageCode
        components[0] = languageCode?.identifier(.alpha2)
            ?? bibliographicAliases[language.lowercased()]
            ?? language
        return components.joined(separator: "-").lowercased()
    }
}

// MARK: - Subtitle mode enum

/// Server-side `subtitle_mode` enum. Empty / nil means "inherit from
/// the next level up" (per-series → library → profile default).
enum SubtitleMode: String, CaseIterable, Codable, Hashable {
    case auto    = "auto"
    case always  = "always"
    case off     = "off"

    var displayLabel: String {
        switch self {
        case .auto:   return "Auto"
        case .always: return "Always"
        case .off:    return "Off"
        }
    }
}

// MARK: - Per-series track prefs

/// Which per-series track preference a v2 write targets. The raw value is
/// the path prefix: `/api/v2/{kind}-prefs/{series_id}`.
enum TrackPreferenceKind: String, Codable, Sendable {
    case audio
    case subtitle
}

/// A per-series preference document: the PUT body, and the members a GET
/// returns besides `profile_id`, `series_id` and `updated_at`.
protocol TrackPrefBody: Codable, Hashable, Sendable {
    static var kind: TrackPreferenceKind { get }

    /// The row the server stores when this body is written over `stored`.
    func applied(over stored: Self?) -> Self
}

extension TrackPrefBody {
    func applied(over stored: Self?) -> Self { self }
}

// MARK: - Per-series subtitle pref

struct SubtitlePrefRequest: TrackPrefBody {
    static let kind = TrackPreferenceKind.subtitle

    let subtitleLanguage: String
    let subtitleTrackIndex: Int
    let externalSubtitlePath: String
    let subtitleMode: String
    let trackSignature: SubtitleTrackSignature?
    /// A deliberate per-series forced-subtitle override. Omitted unless a
    /// control exists for exactly that choice: the server stores any present
    /// value above the profile toggle, so a track or Off pick leaves it nil.
    var showForcedSubtitles: Bool? = nil
}

extension SubtitlePrefRequest {
    /// An omitted `show_forced_subtitles` keeps the stored override.
    func applied(over stored: SubtitlePrefRequest?) -> SubtitlePrefRequest {
        guard showForcedSubtitles == nil, let kept = stored?.showForcedSubtitles else { return self }
        return SubtitlePrefRequest(subtitleLanguage: subtitleLanguage, subtitleTrackIndex: subtitleTrackIndex,
                                   externalSubtitlePath: externalSubtitlePath, subtitleMode: subtitleMode,
                                   trackSignature: trackSignature, showForcedSubtitles: kept)
    }

    /// A GET omits an empty `external_subtitle_path`.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subtitleLanguage = try c.decodeIfPresent(String.self, forKey: .subtitleLanguage) ?? ""
        subtitleTrackIndex = try c.decode(Int.self, forKey: .subtitleTrackIndex)
        externalSubtitlePath = try c.decodeIfPresent(String.self, forKey: .externalSubtitlePath) ?? ""
        subtitleMode = try c.decodeIfPresent(String.self, forKey: .subtitleMode) ?? ""
        trackSignature = try c.decodeIfPresent(SubtitleTrackSignature.self, forKey: .trackSignature)
        showForcedSubtitles = try c.decodeIfPresent(Bool.self, forKey: .showForcedSubtitles)
    }
}

// MARK: - Per-series audio pref

struct AudioPrefRequest: TrackPrefBody {
    static let kind = TrackPreferenceKind.audio

    let audioTrackIndex: Int
    let audioLanguage: String
    let trackSignature: AudioTrackSignature?
}

/// A stored per-series preference as `GET /api/v2/{kind}-prefs/{series_id}`
/// returns it.
struct TrackPrefRow<Body: TrackPrefBody>: Decodable, Sendable {
    let body: Body
    let updatedAt: Date

    private enum CodingKeys: String, CodingKey { case updatedAt }

    init(from decoder: Decoder) throws {
        body = try Body(from: decoder)
        updatedAt = try decoder.container(keyedBy: CodingKeys.self).decode(Date.self, forKey: .updatedAt)
    }
}
