import Foundation

/// Single source of truth for which overlays exist. Order within the
/// array determines the default render order within each position. The
/// entries here mirror `web/src/lib/overlays/registry/*.ts` and the
/// contract's `card-overlays.json` id enum — adding/removing one here
/// MUST be mirrored there, and in the `OverlayId` enum, or stored
/// prefs from one platform will silently drop on another. (The two
/// planned ribbon ids, `imdb_top_250` and `rt_certified_fresh`, are
/// schema-legal but not yet in the web registry.)
enum OverlayRegistry {

    static let all: [OverlayDef] = tech + ratings + metadata + ribbons

    /// Combined badges and the badges whose information each already
    /// shows, mirroring web's `COMBINED_BADGES` in `schema.ts`. Without
    /// this, enabling a combined badge on top of the defaults produces
    /// "4K HDR 4K HDR" stacks.
    private static let combinedBadges: [(combined: OverlayId, covers: [OverlayId])] = [
        (.resolutionHdrAudio, [.resolution, .hdr, .audio, .resolutionHdr]),
        (.resolutionHdr, [.resolution, .hdr]),
    ]

    /// Whether `id` should be hidden because an enabled combined badge
    /// already displays the same information. The user's stored prefs
    /// are left untouched so toggling the combined badge off restores
    /// the badges it hid.
    static func isSuppressed(_ id: OverlayId, by prefs: CardOverlayPrefs) -> Bool {
        combinedBadges.contains { $0.covers.contains(id) && prefs.items[$0.combined]?.enabled == true }
    }

    /// Enabled overlays for a position, in the user's chosen order. Any
    /// overlay not listed in `prefs.order` keeps registry order (`sorted`
    /// is stable).
    ///
    /// Duplicate IDs in `prefs.order` — possible when the wire JSON was
    /// hand-edited or written by an older client — are tolerated: the
    /// first occurrence wins, later ones are dropped, no trap.
    static func enabled(at position: OverlayPosition, in prefs: CardOverlayPrefs) -> [OverlayDef] {
        let candidates = all.filter { def in
            guard let cfg = prefs.items[def.id] else { return false }
            if isSuppressed(def.id, by: prefs) { return false }
            return cfg.enabled && cfg.position == position
        }
        if prefs.order.isEmpty { return candidates }

        // `uniquingKeysWith` keeps the first index a given ID appears
        // at, so a malformed `order` like `[a, b, a]` doesn't trap.
        let rank: [OverlayId: Int] = Dictionary(
            prefs.order.enumerated().map { ($1, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return candidates.sorted {
            (rank[$0.id] ?? Int.max) < (rank[$1.id] ?? Int.max)
        }
    }
}

// MARK: - Tech

extension OverlayRegistry {
    /// Keep the audio format intact, even when its name contains spaces.
    /// With no audio, resolution and dynamic range can each take a line.
    static func formatLines(for id: OverlayId, data: OverlayData) -> [String] {
        guard id == .resolutionHdr || id == .resolutionHdrAudio else { return [] }
        let resolution = MediaTextFormatting.resolution(data.resolution)
        if id == .resolutionHdr && resolution == nil { return [] }
        let video = [resolution, compactHdrSuffix(data.hdr)]
        if id == .resolutionHdrAudio, let audio = nonEmpty(data.audio) {
            return [joinedKey(video), audio].compactMap { $0 }
        }
        return video.compactMap { $0 }
    }
}

private extension OverlayRegistry {

    /// Mirrors web's `compactHdrSuffix` in `mediaFormat.ts`.
    static func compactHdrSuffix(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        if value.contains("DV") { return "DV" }
        if value.contains("HDR10+") { return "HDR10+" }
        return "HDR"
    }

    /// Mirrors web's `hdrIcon`: only exact wordmark matches get a brand
    /// mark; anything else (HLG, combined strings like "HDR10+") renders
    /// as plain text with no icon rather than a wrong generic mark.
    static func hdrIcon(_ value: String?) -> OverlayIconId? {
        guard let value, !value.isEmpty else { return nil }
        if value.contains("DV") { return .dolbyVision }
        if value == "HDR10" { return .hdr10 }
        if value == "HDR" { return .hdr }
        return nil
    }

    /// The combined badge's label already carries an "HDR" suffix, so the
    /// only icon worth doubling up is the Dolby Vision mark — mirrors
    /// web's `resolution_hdr.getIcon`.
    static func resolutionHdrIcon(_ value: String?) -> OverlayIconId? {
        guard let value, value.contains("DV") else { return nil }
        return .dolbyVision
    }

    static func audioIcon(_ value: String?) -> OverlayIconId? {
        guard let value, !value.isEmpty else { return nil }
        // Mirrors web's `audioIcon`: the ATMOS wordmark only for a value it
        // fully expresses, so "TrueHD Atmos" keeps its whole label beside
        // the plain audio icon on every client.
        return value.lowercased() == "atmos" ? .atmos : .volume
    }

    static func videoCodecIcon(_ value: String?) -> OverlayIconId? {
        guard let value, !value.isEmpty else { return nil }
        return value == "AV1" ? .av1 : .film
    }

    /// A value key: the value as the API sent it, or `nil` when it sent none.
    static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// The parts the item has, joined by a space; `nil` when it has none.
    static func joinedKey(_ parts: [String?]) -> String? {
        let key = parts.compactMap(nonEmpty).joined(separator: " ")
        return key.isEmpty ? nil : key
    }

    static let tech: [OverlayDef] = [
        OverlayDef(
            id: .resolution,
            defaultPosition: .topLeft,
            defaultEnabled: true,
            iconId: .monitor,
            iconCapable: true,
            // `MediaTextFormatting.resolution`, not raw uppercase: web renders
            // "4K" for a `2160p` payload and the standalone badge must match it.
            getValue: { MediaTextFormatting.resolution($0.resolution) },
            getValueKey: { nonEmpty($0.resolution) }
        ),
        OverlayDef(
            id: .hdr,
            defaultPosition: .topLeft,
            defaultEnabled: true,
            iconCapable: true,
            getValue: { $0.hdr },
            getIcon: { hdrIcon($0.hdr) },
            getValueKey: { nonEmpty($0.hdr) }
        ),
        OverlayDef(
            id: .resolutionHdr,
            defaultPosition: .topLeft,
            defaultEnabled: false,
            iconCapable: true,
            getValue: { nonEmpty(formatLines(for: .resolutionHdr, data: $0).joined(separator: " ")) },
            getIcon: { resolutionHdrIcon($0.hdr) },
            // The resolution and dynamic range as the API returns them,
            // joined by a space: "2160p DV HDR10", or "1080p" without HDR.
            getValueKey: { data in
                guard let resolution = nonEmpty(data.resolution) else { return nil }
                return joinedKey([resolution, data.hdr])
            }
        ),
        OverlayDef(
            id: .resolutionHdrAudio,
            defaultPosition: .topLeft,
            defaultEnabled: false,
            iconCapable: true,
            // The parts the file has, so a file without a known resolution
            // still shows its audio codec while the audio badge is hidden.
            getValue: { nonEmpty(formatLines(for: .resolutionHdrAudio, data: $0).joined(separator: " ")) },
            // An Atmos or HDR10 mark would repeat words already in the label.
            getIcon: { resolutionHdrIcon($0.hdr) },
            // The API's resolution, dynamic range and audio values joined by
            // a space: "2160p DV HDR10 Atmos", or only the parts the file has.
            getValueKey: { joinedKey([$0.resolution, $0.hdr, $0.audio]) }
        ),
        OverlayDef(
            id: .audio,
            defaultPosition: .topLeft,
            defaultEnabled: true,
            iconCapable: true,
            getValue: { $0.audio },
            getIcon: { audioIcon($0.audio) },
            getValueKey: { nonEmpty($0.audio) }
        ),
        OverlayDef(
            id: .audioChannels,
            defaultPosition: .topLeft,
            defaultEnabled: false,
            iconId: .volume,
            iconCapable: true,
            getValue: { $0.audioChannels },
            getValueKey: { nonEmpty($0.audioChannels) }
        ),
        OverlayDef(
            id: .videoCodec,
            defaultPosition: .topLeft,
            defaultEnabled: false,
            iconId: .film,
            iconCapable: true,
            getValue: { $0.videoCodec },
            getIcon: { videoCodecIcon($0.videoCodec) },
            getValueKey: { nonEmpty($0.videoCodec) }
        ),
        OverlayDef(
            id: .container,
            defaultPosition: .bottomLeft,
            defaultEnabled: false,
            iconCapable: false,
            getValue: { $0.container },
            getValueKey: { nonEmpty($0.container) }
        ),
        OverlayDef(
            id: .aspectRatio,
            defaultPosition: .bottomRight,
            defaultEnabled: false,
            iconId: .layout,
            iconCapable: true,
            getValue: { $0.aspectRatio },
            getValueKey: { nonEmpty($0.aspectRatio) }
        ),
        OverlayDef(
            id: .releaseType,
            defaultPosition: .bottomLeft,
            defaultEnabled: true,
            iconCapable: false,
            getValue: { $0.releaseType },
            getValueKey: { nonEmpty($0.releaseType) }
        ),
        OverlayDef(
            id: .edition,
            defaultPosition: .bottomLeft,
            defaultEnabled: false,
            iconCapable: false,
            getValue: { $0.edition },
            getValueKey: { nonEmpty($0.edition) }
        ),
        OverlayDef(
            id: .multiAudio,
            defaultPosition: .bottomRight,
            defaultEnabled: false,
            iconId: .languages,
            iconCapable: true,
            getValue: { ($0.multiAudio == true) ? AppLanguage.string(.overlaysMultiAudio) : nil }
        ),
        OverlayDef(
            id: .multiSub,
            defaultPosition: .bottomRight,
            defaultEnabled: false,
            iconId: .subtitles,
            iconCapable: true,
            getValue: { ($0.multiSub == true) ? AppLanguage.string(.overlaysSubtitles) : nil }
        ),
    ]
}

// MARK: - Ratings

private extension OverlayRegistry {

    // A rating badge carries its source's mark in the label ("IMDb 8.5",
    // "RT 93%"), the same plain-text mark title pages use, so a score never
    // shows without its source. Badges draw no source artwork, so they are
    // not icon-capable and the per-badge icon toggle does not apply. (TMDB's
    // logo is too wide for a badge; title pages use it instead.)
    static func ratingScore(_ value: Double?) -> String? {
        value.map(DisplayRating.oneDecimal)
    }

    static func ratingScore(_ value: Int?) -> String? {
        value.map { "\($0)%" }
    }

    static func ratingLabel(_ mark: String, _ score: String?) -> String? {
        score.map { "\(mark) \($0)" }
    }

    /// A rating badge. Ratings default to the left-edge rail: the top-right
    /// corner they once shared shows watch status.
    static func rating(
        _ id: OverlayId,
        mark: String,
        accent: String,
        score: @escaping (OverlayData) -> String?
    ) -> OverlayDef {
        OverlayDef(
            id: id,
            defaultPosition: .leftEdge,
            defaultEnabled: false,
            defaultAccent: accent,
            iconCapable: false,
            getValue: { ratingLabel(mark, score($0)) },
            sourceMark: mark,
            getScore: score
        )
    }

    static let ratings: [OverlayDef] = [
        rating(.ratingImdb, mark: "IMDb", accent: "#f5c518") { ratingScore($0.ratingImdb) },
        rating(.ratingTmdb, mark: "TMDB", accent: "#01b4e4") { ratingScore($0.ratingTmdb) },
        rating(.ratingRt, mark: "RT", accent: "#fa320a") { ratingScore($0.ratingRtCritic) },
        rating(.ratingRtAudience, mark: "RT Audience", accent: "#fa6400") { ratingScore($0.ratingRtAudience) },
        OverlayDef(
            id: .contentRating,
            defaultPosition: .bottomRight,
            defaultEnabled: false,
            iconId: .shield,
            iconCapable: true,
            getValue: { $0.contentRating },
            getValueKey: { nonEmpty($0.contentRating) }
        ),
        OverlayDef(
            id: .advisoryAge,
            defaultPosition: .bottomRight,
            defaultEnabled: false,
            iconId: .users,
            iconCapable: true,
            getValue: { data in
                guard let age = data.advisoryAge, age > 0 else { return nil }
                return "\(age)+"
            }
        ),
    ]
}

// MARK: - Metadata

private extension OverlayRegistry {

    /// Display name for a language tag in the app's language, matching
    /// web's `formatLanguage` (CLDR names, so "en" → "English" not "EN").
    /// A tag CLDR can't name falls back to the uppercased code rather than
    /// web's "Unknown language (…)" sentence, which doesn't fit a badge.
    static func formatLanguageName(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return LocaleFormat.languageName(trimmed) ?? trimmed.uppercased()
    }

    static let metadata: [OverlayDef] = [
        OverlayDef(
            id: .year,
            defaultPosition: .bottomLeft,
            defaultEnabled: false,
            iconCapable: false,
            getValue: { data in
                guard let year = data.year, year > 0 else { return nil }
                return LocaleFormat.integer(year)
            }
        ),
        OverlayDef(
            id: .runtime,
            defaultPosition: .bottomLeft,
            defaultEnabled: false,
            iconId: .clock,
            iconCapable: true,
            getValue: { MediaTextFormatting.runtime(minutes: $0.runtime) }
        ),
        OverlayDef(
            id: .originalLanguage,
            defaultPosition: .bottomLeft,
            defaultEnabled: false,
            iconId: .globe,
            iconCapable: true,
            getValue: { formatLanguageName($0.originalLanguage) },
            getValueKey: { nonEmpty($0.originalLanguage) }
        ),
        OverlayDef(
            id: .studio,
            defaultPosition: .bottomRight,
            defaultEnabled: false,
            iconId: .building,
            iconCapable: true,
            getValue: { $0.studio },
            getValueKey: { nonEmpty($0.studio) }
        ),
        OverlayDef(
            id: .network,
            defaultPosition: .bottomRight,
            defaultEnabled: false,
            iconId: .tv,
            iconCapable: true,
            getValue: { $0.network },
            getValueKey: { nonEmpty($0.network) }
        ),
    ]
}

// MARK: - Ribbons

private extension OverlayRegistry {

    /// The statuses every client recognizes, as web's `formatShowStatus`
    /// groups their spellings.
    enum ShowStatus: String {
        case returning = "Returning"
        case ended = "Ended"
        case cancelled = "Cancelled"
        case upcoming = "Upcoming"

        init?(_ value: String) {
            switch value.lowercased() {
            case "returning", "returning series", "continuing", "in_production", "in production":
                self = .returning
            case "ended":
                self = .ended
            case "cancelled", "canceled":
                self = .cancelled
            case "upcoming", "planned":
                self = .upcoming
            default:
                return nil
            }
        }
    }

    /// The badge's label in the app language. The recognized spellings and
    /// the pass-through default must stay identical to web's or the same
    /// library renders different ribbons per platform.
    static func formatShowStatus(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        switch ShowStatus(value) {
        case .returning: return AppLanguage.string(.overlaysReturning)
        case .ended: return AppLanguage.string(.overlaysEnded)
        case .cancelled: return AppLanguage.string(.overlaysCancelled)
        case .upcoming: return AppLanguage.string(.overlaysUpcoming)
        case nil: return value
        }
    }

    /// The value key: the normalized English status, whatever the app
    /// language, so every client matches the same per-value images.
    static func showStatusKey(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return ShowStatus(value)?.rawValue ?? value
    }

    static let ribbons: [OverlayDef] = [
        OverlayDef(
            id: .showStatus,
            defaultPosition: .rightEdge,
            defaultEnabled: false,
            iconId: .tv,
            iconCapable: true,
            getValue: { formatShowStatus($0.showStatus) },
            getValueKey: { showStatusKey($0.showStatus) }
        ),
        OverlayDef(
            id: .imdbTop250,
            defaultPosition: .rightEdge,
            defaultEnabled: false,
            iconId: .ribbon,
            defaultAccent: "#f5c518",
            iconCapable: true,
            getValue: { data in
                guard let rank = data.imdbTop250 else { return nil }
                return "#\(rank)"
            }
        ),
        OverlayDef(
            id: .rtCertifiedFresh,
            defaultPosition: .rightEdge,
            defaultEnabled: false,
            defaultAccent: "#fa320a",
            // Same rule as the rating badges: the source's text mark, no artwork.
            iconCapable: false,
            getValue: { $0.rtCertifiedFresh == true ? "RT Certified Fresh" : nil }
        ),
    ]
}
