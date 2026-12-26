import Foundation

/// Pure artwork selection for the tvOS focus hero. Kept outside the tvOS
/// compilation guard so the iOS-hosted unit tests can exercise the transition
/// from section data to detail enrichment.
struct TVHeroArtwork: Equatable {
    let url: String
    let thumbhash: String?
    /// Set when the artwork is a cover or poster standing in for a missing
    /// backdrop. The hero draws it framed at this shape instead of
    /// stretching it across the backdrop area.
    var coverAspect: MediaCardAspect? = nil

    init?(url: String?, thumbhash: String?, coverAspect: MediaCardAspect? = nil) {
        guard let url, !url.isEmpty else { return nil }
        self.url = url
        self.thumbhash = thumbhash
        self.coverAspect = coverAspect
    }
}

enum TVHeroEnrichmentState: Equatable {
    case notStarted
    case loading
    case completed
    case failed

    var permitsFallback: Bool {
        self == .completed || self == .failed
    }
}

enum TVHeroArtworkResolver {
    static func resolve(
        sectionBackdrop: TVHeroArtwork?,
        fallback: TVHeroArtwork?,
        prefersEnrichedBackdrop: Bool,
        canLoadEnrichment: Bool,
        enrichmentState: TVHeroEnrichmentState,
        enrichedBackdrop: TVHeroArtwork?
    ) -> TVHeroArtwork? {
        if !prefersEnrichedBackdrop, let sectionBackdrop {
            return sectionBackdrop
        }

        guard canLoadEnrichment else {
            return sectionBackdrop ?? fallback
        }
        guard enrichmentState.permitsFallback else {
            // Do not paint the poster while detail enrichment is in flight:
            // that creates a conspicuous portrait-to-landscape flash. The
            // first image displayed should be the real backdrop.
            return nil
        }
        return enrichedBackdrop ?? sectionBackdrop ?? fallback
    }
}

#if os(tvOS)
import SwiftUI
import UIKit
import Nuke

// MARK: - Content payload

/// Display payload for the focus marquee (§5.4/§5.5), built from
/// section-item models only (§9): render whatever synopsis/badge/runtime
/// fields the payload already carries, omit what's missing, and never
/// block on a per-item detail fetch.
struct TVMarqueeContent: Equatable {
    /// Presentation identity. Includes the source row so the same item
    /// focused from a different row still reads as a swap.
    let id: String
    /// The previewed item's content id — keys the low-priority detail
    /// enrichment (§9 backfill). `nil` for request previews.
    let contentId: String?
    /// Stable identity of the source row (`ResolvedSection.id`). Row
    /// changes are detected on this, never on the display title, which
    /// adjacent sections may share. `nil` for previews without a section.
    let rowId: String?
    /// The source row's title (`Continue Watching`). Not rendered — the
    /// row's own header names the source — but kept for the VoiceOver
    /// description and presentation identity.
    let eyebrow: String
    let title: String
    /// Optional server logo art that may replace the text title once
    /// cached — the title always renders as text first.
    let logoUrl: String?
    /// Technical capability chips (`4K · DOLBY VISION · ATMOS`).
    let badges: [String]
    /// Dot-joined identity tokens: year · genre · runtime, or
    /// `S2 E7 · episode title · 45m · 23m left` for episodes.
    let metaParts: [String]
    /// The card's one external rating (IMDb, else TMDB), drawn as its mark
    /// and score after `metaParts`. Never set for episodes.
    let rating: DisplayRating?
    /// Tokens that follow the rating (Continue Watching's `23 min left`).
    let trailingMetaParts: [String]
    /// Where runtime belongs in `metaParts`. Detail enrichment inserts its
    /// fallback here when a lightweight section payload omitted runtime.
    let runtimeMetaIndex: Int
    /// Runtime already supplied by the section payload, if present. Kept
    /// separately so a detail fallback can be added without duplicating it.
    let runtimeText: String?
    var synopsis: String?
    /// A genuine landscape backdrop from the section payload. This must stay
    /// separate from the poster fallback so the hero can wait for detail
    /// enrichment without briefly painting a portrait poster first.
    let backdropUrl: String?
    let backdropThumbhash: String?
    let fallbackArtworkUrl: String?
    let fallbackArtworkThumbhash: String?
    /// The fallback artwork's shape when the hero should frame it as a cover:
    /// square for audiobooks, 2:3 for posters. Nil stretches it across the
    /// backdrop area, as an episode still is.
    var fallbackArtworkAspect: MediaCardAspect? = nil
    /// The item-level overlay bag is retained so Continue Watching can replace
    /// only file-specific values while preserving ratings and other card data.
    let baseOverlayData: OverlayData?
    let contentRatingBadge: String?
    /// Invalidates saved-file metadata when playback progress reports a newer
    /// server revision for the same Continue Watching item.
    let progressUpdatedAt: String?
    /// Continue Watching resumes the saved file rather than the server's
    /// globally best-ranked file, so its passive labels must describe that
    /// same saved file too.
    let prefersLastUsedPlaybackMetadata: Bool
    /// Episodes carry only their low-res still in the section payload, so the
    /// root hero upgrades to the series backdrop from detail enrichment rather
    /// than blowing the still up full-width.
    let isEpisode: Bool
    /// `backdropUrl` is the episode's series backdrop from the card itself
    /// (`episode_parent_artwork`), so the hero needs no detail enrichment.
    var backdropIsSeriesArtwork = false
    /// The library the previewed card opens in (the page's, else its row's),
    /// so detail enrichment warms the detail Select opens.
    var libraryId: Int? = nil
    /// Rebuilt from the current section watch state and profile preference.
    let protectsEpisodeImages: Bool
    /// Series hierarchy to warm while this card is resting under focus. A
    /// Series card points at itself; a Continue Watching episode points at its
    /// parent Series and current season. Other episode rows deliberately leave
    /// this nil so ordinary browsing does not fan out extra requests.
    let seriesContextId: String?
    let seriesContextSeasonNumber: Int?
    /// Request previews (the Requests page): the stage track and a status
    /// sentence drawn under the synopsis. Nil for catalog items.
    var requestProgress: RequestProgress? = nil
    var requestStatusText: String? = nil
    /// The card's on-view translation inputs (`pending_translation_language`
    /// and `machine_translated_fields`). Nil for previews without a card.
    var pendingTranslationLanguage: String? = nil
    var machineTranslatedFields: [String]? = nil
    /// The card belongs to a Featured section. Only these translate on view,
    /// matching web, where only the visible Featured slide does; cards in
    /// ordinary rows show a landed translation but never start a job.
    var translatesOnView = false
    /// Spoiler protection dropped the synopsis, so a landed translation must
    /// not bring it back.
    var hidesSynopsis = false
    /// Display-only status the marquee draws in its detail line; set by
    /// `TVSkylineMarquee` from ``CardDescriptionTranslation``.
    var translationStatus: DescriptionTranslationStatus? = nil
}

extension TVMarqueeContent {
    init(
        item: SectionItem,
        rowId: String? = nil,
        rowTitle: String,
        isContinueWatching: Bool = false,
        isFeatured: Bool = false,
        spoilers: EpisodeSpoilerSettings = .off
    ) {
        let isEpisode = item.isEpisodeItem
        // Drop the unwatched episode's description and stills. Keep series
        // artwork in either slot while detail enrichment resolves the hero.
        let hidesSynopsis = spoilers.hidesOverview(for: item)
        let state = EpisodeWatchState(sectionItem: item)
        let hidesBackdrop = isEpisode && spoilers.hidesImage(for: state, isEpisodeStill: item.backdropIsEpisodeStill)
        let hidesPoster = isEpisode && spoilers.hidesImage(for: state, isEpisodeStill: item.posterIsEpisodeStill)
        let isSeries = SiloMediaType.isSeries(item.type)
        // Series art is never a still, so spoiler protection leaves it shown.
        let seriesBackdrop = item.episodeSeriesBackdrop
        let backdrop: (url: String?, thumbhash: String?) = if let seriesBackdrop {
            (seriesBackdrop.url, seriesBackdrop.thumbhash)
        } else if hidesBackdrop {
            (nil, nil)
        } else {
            (Self.nonEmpty(item.backdropUrl), item.backdropThumbhash)
        }

        var meta: [String] = []
        if isEpisode {
            if let token = Self.episodeToken(
                season: item.seasonNumber, episode: item.episodeNumber,
                labels: item.episodeLabels, airDate: item.airDate
            ) {
                meta.append(token)
            }
            meta.append(item.title)
        } else {
            if let year = item.year, year > 0 { meta.append(LocaleFormat.integer(year)) }
            if let genre = item.genres?.first(where: { !$0.isEmpty }) { meta.append(genre) }
        }

        let runtimeMetaIndex = meta.count
        let runtimeText = Self.lengthText(
            runtimeMinutes: item.runtime,
            durationSeconds: item.durationSeconds
        )
        if let runtimeText { meta.append(runtimeText) }
        let rating = isEpisode
            ? nil
            : DisplayRating.primaryCard(imdb: item.ratingImdb, tmdb: item.ratingTmdb)
        // A runtime is useful everywhere; remaining time is resume-state
        // information and belongs exclusively to a genuinely started item in
        // Continue Watching. Unstarted next-up items therefore show no value.
        var trailingMeta: [String] = []
        if isContinueWatching,
           let timeLeft = Self.timeLeftText(
               position: item.positionSeconds,
               duration: item.durationSeconds
           ) {
            trailingMeta.append(timeLeft)
        }

        let badges = Self.badges(from: item.overlaySummary)
        let contentRatingBadge = Self.nonEmpty(item.contentRating)?.uppercased()

        self.init(
            id: "\(rowTitle)#\(item.contentId)",
            contentId: item.contentId,
            rowId: rowId,
            eyebrow: rowTitle,
            // Episodes headline with their series (`SEVERANCE`); the
            // episode itself moves to the meta line per §5.4.
            title: isEpisode ? (item.seriesTitle ?? item.title) : item.title,
            logoUrl: item.logoUrl,
            badges: badges,
            metaParts: meta,
            rating: rating,
            trailingMetaParts: trailingMeta,
            runtimeMetaIndex: runtimeMetaIndex,
            runtimeText: runtimeText,
            synopsis: hidesSynopsis ? nil : item.overview,
            backdropUrl: backdrop.url,
            backdropThumbhash: backdrop.thumbhash,
            fallbackArtworkUrl: hidesPoster ? nil : Self.nonEmpty(item.posterUrl),
            fallbackArtworkThumbhash: hidesPoster ? nil : item.posterThumbhash,
            fallbackArtworkAspect: Self.coverAspect(for: item, hidesPoster: hidesPoster),
            baseOverlayData: OverlayData.from(item),
            contentRatingBadge: contentRatingBadge,
            progressUpdatedAt: item.progressUpdatedAt,
            prefersLastUsedPlaybackMetadata: isContinueWatching,
            isEpisode: isEpisode,
            backdropIsSeriesArtwork: seriesBackdrop != nil,
            protectsEpisodeImages: isEpisode && spoilers.hidesImage(for: state),
            seriesContextId: isSeries
                ? item.contentId
                : (isEpisode && isContinueWatching ? item.seriesId : nil),
            seriesContextSeasonNumber: isEpisode && isContinueWatching
                ? item.seasonNumber
                : nil,
            pendingTranslationLanguage: hidesSynopsis ? nil : item.pendingTranslationLanguage,
            machineTranslatedFields: hidesSynopsis ? nil : item.machineTranslatedFields,
            translatesOnView: isFeatured && !hidesSynopsis,
            hidesSynopsis: hidesSynopsis
        )
    }

    /// The on-view translation the marquee may start for this card: a
    /// Featured card, in `auto` mode, while its description is missing in
    /// `pendingLanguage` (from ``CardDescriptionTranslation``, nil once a
    /// translation landed).
    func onViewTranslationRequest(
        pendingLanguage: String?,
        mode: MetadataAIStatus.OnViewMode
    ) -> TVMarqueeTranslationRequest? {
        guard translatesOnView, mode == .auto, let contentId,
              let pendingLanguage, !pendingLanguage.isEmpty else { return nil }
        return TVMarqueeTranslationRequest(contentId: contentId, language: pendingLanguage)
    }

    // MARK: Formatting

    /// Badge chips from the section payload's `OverlaySummary` — the
    /// marquee shows the headline trio (resolution, dynamic range,
    /// audio). Resolution uses the card overlays' label (`1080p`, `4K`);
    /// dynamic range and audio are uppercased to the §4.1 badge style.
    private static func badges(from summary: OverlaySummary?) -> [String] {
        guard let summary else { return [] }
        var badges: [String] = []
        if let resolution = MediaTextFormatting.resolution(summary.resolution) {
            badges.append(resolution)
        }
        if let hdr = nonEmpty(summary.hdr) {
            badges.append(hdr.localizedCaseInsensitiveContains("dv") || hdr.localizedCaseInsensitiveContains("dolby")
                ? "DOLBY VISION"  // i18n-ignore: technical badge token
                : hdr.uppercased())
        }
        if let audio = nonEmpty(summary.audio) {
            badges.append(audio.localizedCaseInsensitiveContains("atmos") ? "ATMOS" : audio.uppercased())  // i18n-ignore: technical badge token
        }
        return badges
    }

    /// "S1 E2", or the air date for an episode of a date-labeled series.
    private static func episodeToken(season: Int?, episode: Int?, labels: String?, airDate: String?) -> String? {
        switch (season, episode) {
        case let (season?, episode?):
            return EpisodeLabel.text(season: season, episode: episode, style: .spaced, labels: labels, airDate: airDate)
        case let (season?, nil): return AppLanguage.string(.homeSeasonOnly(LocaleFormat.integer(season)))
        case let (nil, episode?): return AppLanguage.string(.homeEpisodeOnly(LocaleFormat.integer(episode)))
        default: return nil
        }
    }

    /// `23m left` for items with a live resume point, mirroring the
    /// progress rules MediaRow uses for its bars.
    private static func timeLeftText(position: Double?, duration: Double?) -> String? {
        guard let position, let duration,
              duration > 0, position > 0, position < duration,
              position / duration < 0.95 else {
            return nil
        }
        let remaining = max(Int(((duration - position) / 60).rounded(.up)), 1)
        return MediaTextFormatting.runtime(minutes: remaining).map { AppLanguage.string(.homeTimeLeft($0)) }
    }

    /// Episode/movie length: the metadata runtime when present, else
    /// derived from the file duration the payload already carries.
    private static func lengthText(runtimeMinutes: Int?, durationSeconds: Double?) -> String? {
        if let text = MediaTextFormatting.runtime(minutes: runtimeMinutes) { return text }
        guard let durationSeconds, durationSeconds > 0 else { return nil }
        return MediaTextFormatting.runtime(minutes: Int((durationSeconds / 60).rounded()))
    }

    /// How the hero frames this item's poster when it has no backdrop. An
    /// episode's poster can be a landscape still, so it keeps the stretch.
    private static func coverAspect(for item: SectionItem, hidesPoster: Bool) -> MediaCardAspect? {
        guard !hidesPoster else { return nil }
        if item.isAudiobook { return .square }
        if item.isEpisodeItem || item.posterIsEpisodeStill == true { return nil }
        return .poster
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}

/// A Featured card the marquee translates once focus rests on it.
struct TVMarqueeTranslationRequest: Hashable {
    let contentId: String
    let language: String
}

// MARK: - Continue Watching playback metadata

/// The two existing Home metadata surfaces consume this same projection: the
/// marquee chips beneath the logo and the configured card-overlay pills. It
/// changes values only when Continue Watching has an exact saved file id.
struct TVContinueWatchingPlaybackPresentation: Equatable {
    let overlayData: OverlayData
    let badges: [String]
}

@MainActor
final class TVContinueWatchingPlaybackMetadataStore {
    static let shared = TVContinueWatchingPlaybackMetadataStore()

    /// One observable value per item, so a commit re-renders only the views
    /// that read that item rather than every Continue Watching card.
    @Observable
    @MainActor
    fileprivate final class Slot {
        var presentation: TVContinueWatchingPlaybackPresentation?
    }

    private var slots: [String: Slot] = [:]
    private var loadedRevisionByCacheKey: [String: String] = [:]
    private var detailByCacheKey: [String: ItemDetail] = [:]
    private var requestedRevisionByCacheKey: [String: String] = [:]
    /// Server and profile the values above belong to. AuthService purges the
    /// shared detail cache on identity changes but not this store.
    private var identity: String?

    private init() {}

    func presentation(for contentId: String?, libraryId: Int? = nil) -> TVContinueWatchingPlaybackPresentation? {
        guard let contentId else { return nil }
        return slot(for: CacheKey.itemDetail(contentId, libraryId: libraryId)).presentation
    }

    /// Created on first read, so a card observes its slot before the value lands.
    private func slot(for key: String) -> Slot {
        if let slot = slots[key] { return slot }
        let slot = Slot()
        slots[key] = slot
        return slot
    }

    /// Drops everything cached for a previous server or profile, so one
    /// profile's saved-file labels never show for another.
    private func resetIfIdentityChanged() {
        let current = "\(ServerRegistry.shared.activeServerId ?? "")|\(AuthService.shared.profileId ?? "")"
        guard current != identity else { return }
        identity = current
        loadedRevisionByCacheKey.removeAll()
        detailByCacheKey.removeAll()
        requestedRevisionByCacheKey.removeAll()
        for slot in slots.values where slot.presentation != nil {
            slot.presentation = nil
        }
    }

    @discardableResult
    func load(item: SectionItem, libraryId: Int? = nil) async -> ItemDetail? {
        await load(
            contentId: item.contentId,
            progressUpdatedAt: item.progressUpdatedAt,
            baseOverlayData: OverlayData.from(item),
            libraryId: libraryId
        )
    }

    @discardableResult
    func load(
        contentId: String,
        progressUpdatedAt: String?,
        baseOverlayData: OverlayData?,
        libraryId: Int? = nil
    ) async -> ItemDetail? {
        resetIfIdentityChanged()
        let revision = progressUpdatedAt ?? ""
        let key = CacheKey.itemDetail(contentId, libraryId: libraryId)
        if loadedRevisionByCacheKey[key] == revision,
           let detail = detailByCacheKey[key] {
            return detail
        }

        // A newly reported progress revision may carry a newly selected file,
        // so bypass an older item-detail cache in that one case. Initial Home
        // paint can still reuse the normal shared detail cache immediately.
        let hasChangedRevision = loadedRevisionByCacheKey[key].map { $0 != revision } ?? false
        if !hasChangedRevision,
           let cached: ItemDetail = ResponseCache.shared.get(key) {
            commit(
                detail: cached,
                cacheKey: key,
                revision: revision,
                baseOverlayData: baseOverlayData
            )
            return cached
        }

        requestedRevisionByCacheKey[key] = revision
        guard let detail = try? await MetadataRequestPool.shared.itemDetail(
            contentId: contentId,
            libraryId: libraryId,
            // Always key the flight by progress revision. An initial request
            // and a newer revision can otherwise overlap before either one
            // publishes `loadedRevisionByCacheKey`, causing the newer caller
            // to join the older payload and mislabel it as current.
            freshnessDiscriminator: "continue-watching:\(revision)"
        ), requestedRevisionByCacheKey[key] == revision else { return nil }

        ResponseCache.shared.set(detail, for: key)
        commit(
            detail: detail,
            cacheKey: key,
            revision: revision,
            baseOverlayData: baseOverlayData
        )
        return detail
    }

    private func commit(
        detail: ItemDetail,
        cacheKey key: String,
        revision: String,
        baseOverlayData: OverlayData?
    ) {
        detailByCacheKey[key] = detail
        loadedRevisionByCacheKey[key] = revision

        let presentation = baseOverlayData.flatMap {
            Self.presentation(detail: detail, baseOverlayData: $0)
        }
        let slot = self.slot(for: key)
        if slot.presentation != presentation {
            slot.presentation = presentation
        }
    }

    private static func presentation(
        detail: ItemDetail,
        baseOverlayData: OverlayData
    ) -> TVContinueWatchingPlaybackPresentation? {
        guard let lastFileId = detail.userData?.lastFileId,
              let version = detail.versions?.first(where: { $0.fileId == lastFileId }) else {
            // No exact saved version means the existing server summary remains
            // authoritative; never replace it with a guessed file.
            return nil
        }

        let audioTrack = selectedAudioTrack(in: version)
        let audioCodec = audioLabel(audioTrack, codec: audioTrack?.codec)
            ?? audioLabel(nil, codec: version.codecAudio)
        let audioLayout = compactAudioLayout(audioTrack)
        let hdr = dynamicRangeLabel(version)

        var overlayData = baseOverlayData
        overlayData.resolution = version.resolution
        overlayData.hdr = hdr
        overlayData.audio = audioCodec ?? audioLayout
        overlayData.audioChannels = audioLayout
        overlayData.videoCodec = DetailPlaybackFormatting.normalizedVideoCodec(version.codecVideo)
        overlayData.container = version.container
        overlayData.multiAudio = (version.audioTracks?.count ?? 0) > 1
        overlayData.multiSub = (version.subtitleTracks?.count ?? 0) > 1

        var badges: [String] = []
        if let resolution = MediaTextFormatting.resolution(version.resolution) {
            badges.append(resolution)
        }
        if let hdr {
            badges.append(hdr.localizedCaseInsensitiveContains("dv") ? "DOLBY VISION" : hdr.uppercased())  // i18n-ignore: technical badge token
        }
        if audioCodec == atmosLabel {
            badges.append(atmosLabel.uppercased())
        } else {
            let audioBadge = [audioCodec, audioLayout]
                .compactMap { $0 }
                .reduce(into: [String]()) { values, value in
                    if !values.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
                        values.append(value)
                    }
                }
                .joined(separator: " ")
            if !audioBadge.isEmpty { badges.append(audioBadge.uppercased()) }
        }

        return TVContinueWatchingPlaybackPresentation(
            overlayData: overlayData,
            badges: badges
        )
    }

    private static func selectedAudioTrack(in version: FileVersion) -> AudioTrack? {
        guard let tracks = version.audioTracks, !tracks.isEmpty else { return nil }
        if let effective = version.effectiveAudioTrackIndex {
            if let streamMatch = tracks.first(where: { $0.index == effective }) {
                return streamMatch
            }
            if tracks.indices.contains(effective) {
                return tracks[effective]
            }
        }
        return tracks.first(where: { $0.isDefault == true }) ?? tracks.first
    }

    private static let atmosLabel = "Atmos"  // i18n-ignore: overlay data in the server's audio format

    private static let dtsHDLabel = "DTS-HD"  // i18n-ignore: overlay data in the server's audio format

    /// The track's label by the rules of the server's card summary: an Atmos
    /// profile decides, then the first title that names any format may refine
    /// a codec it fits, or stand in for a missing one.
    private static func audioLabel(_ track: AudioTrack?, codec: String?) -> String? {
        if audioFormat(in: track?.profile) == atmosLabel { return atmosLabel }
        let label = audioFormat(in: codec)
        let titled = audioFormat(in: track?.title) ?? audioFormat(in: track?.embeddedTitle)
        switch label {
        case nil:
            return titled ?? DetailPlaybackFormatting.normalizedAudioCodec(codec)
        case "EAC3", "TrueHD":
            return titled == atmosLabel ? atmosLabel : label
        case "DTS":
            return titled == dtsHDLabel ? dtsHDLabel : label
        default:
            return label
        }
    }

    /// Match the server's normalizeAudioCandidates order for both codecs and titles.
    private static let audioFormats = [
        ("atmos", atmosLabel), ("truehd", "TrueHD"),
        ("dts-hd", dtsHDLabel), ("dts:x", dtsHDLabel), ("dtsx", dtsHDLabel), ("dts", "DTS"),
        ("eac3", "EAC3"), ("e-ac-3", "EAC3"), ("dd+", "EAC3"), ("ac3", "AC3"), ("ac-3", "AC3"),
        ("aac", "AAC"), ("flac", "FLAC"),
    ]

    private static func audioFormat(in text: String?) -> String? {
        guard let text = text?.lowercased() else { return nil }
        return audioFormats.first { text.contains($0.0) }?.1
    }

    private static func compactAudioLayout(_ track: AudioTrack?) -> String? {
        guard let track else { return nil }
        if let layout = track.channelLayout?.trimmingCharacters(in: .whitespacesAndNewlines),
           !layout.isEmpty {
            let lowered = layout.lowercased()
            if lowered.contains("7.1") { return "7.1" }
            if lowered.contains("5.1") { return "5.1" }
            if lowered.contains("stereo") || lowered == "2.0" { return "Stereo" }  // i18n-ignore: overlay data in the server's audio format
            return layout
        }
        switch track.channels {
        case 1: return "Mono"  // i18n-ignore: overlay data in the server's audio format
        case 2: return "Stereo"  // i18n-ignore: overlay data in the server's audio format
        case 6: return "5.1"
        case 8: return "7.1"
        case let channels?: return "\(channels)ch"
        case nil: return nil
        }
    }

    /// The server's card label for the file's range: "DV HDR10", "HDR10+",
    /// "HLG", or "HDR" when it says no more than that.
    private static func dynamicRangeLabel(_ version: FileVersion) -> String? {
        let tracks = version.videoTracks ?? []
        let hasDolbyVision = tracks.contains {
            TrackLabels.nonEmpty($0.dolbyVision) != nil || $0.videoRangeType?.lowercased().hasPrefix("dovi") == true
        }
        let range = tracks.lazy.compactMap { track -> String? in
            let rangeClass = track.videoRangeType?.lowercased() ?? ""
            if track.hdr10Plus == true || rangeClass.hasSuffix("hdr10plus") { return "HDR10+" }  // i18n-ignore: technical token
            if rangeClass.hasSuffix("hdr10") { return "HDR10" }  // i18n-ignore: technical token
            if rangeClass.hasSuffix("hlg") { return "HLG" }  // i18n-ignore: technical token
            // A class of only "DOVI" or "DOVIWithEL" leaves the base layer's
            // range to its transfer function.
            let transfer = track.colorTransfer?.lowercased() ?? ""
            if transfer.contains("smpte2084") { return "HDR10" }  // i18n-ignore: technical token
            if transfer.contains("arib-std-b67") { return "HLG" }  // i18n-ignore: technical token
            return nil
        }.first
        let tokens = [hasDolbyVision ? "DV" : nil, range].compactMap { $0 }  // i18n-ignore: technical token
        if !tokens.isEmpty { return tokens.joined(separator: " ") }
        return version.hdr == true ? "HDR" : nil  // i18n-ignore: technical token
    }
}

// MARK: - Detail enrichment

/// Fields the marquee wants but section payloads don't carry yet (§9:
/// air date, cast) — backfilled from a cached, low-priority item-detail
/// fetch that never blocks or delays the marquee itself.
struct TVMarqueeEnrichment: Equatable {
    /// `Aired Mar 12, 2026 · Pedro Pascal, Bella Ramsey, Anna Torv`
    /// The episode's air date as the server sent it (`yyyy-MM-dd`); formatted
    /// into the detail line in the language the marquee shows.
    let airDate: String?
    let castNames: [String]
    /// Recommendation payloads may omit the age/content rating even though
    /// item detail carries it. Keep that fallback with the other marquee
    /// enrichment so For You renders the same leading rating pill as Home.
    let contentRatingBadge: String?
    /// Item-detail runtime fills section payloads that omit it (notably some
    /// recommendation and library rows). Kept raw and formatted when read,
    /// so a cached enrichment follows a language change.
    let runtimeMinutes: Int?

    var runtimeText: String? { MediaTextFormatting.runtime(minutes: runtimeMinutes) }
    /// The detail-level backdrop may be an episode still or fallback series
    /// artwork. Its provenance follows it through hero resolution.
    let backdropUrl: String?
    let backdropThumbhash: String?

    let backdropIsEpisodeStill: Bool?
    /// Detail asks for the poster at its 460 pt cover size, sharper than the
    /// row card's. The hero uses it when it frames a cover.
    let posterUrl: String?
    let posterThumbhash: String?

    init(detail: ItemDetail) {
        if let seriesBackdrop = detail.episodeSeriesBackdrop {
            backdropUrl = seriesBackdrop.url
            backdropThumbhash = seriesBackdrop.thumbhash
            backdropIsEpisodeStill = false
        } else {
            backdropUrl = detail.backdropUrl
            backdropThumbhash = detail.backdropThumbhash
            backdropIsEpisodeStill = detail.backdropIsEpisodeStill
        }
        posterUrl = detail.posterIsEpisodeStill == true ? nil : detail.posterUrl
        posterThumbhash = detail.posterIsEpisodeStill == true ? nil : detail.posterThumbhash
        let trimmedRating = detail.contentRating?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        contentRatingBadge = trimmedRating?.isEmpty == false
            ? trimmedRating?.uppercased()
            : nil
        runtimeMinutes = detail.runtime
        airDate = detail.airDate.flatMap { $0.isEmpty ? nil : $0 }
        castNames = (detail.cast ?? [])
            .sorted { ($0.order ?? Int.max) < ($1.order ?? Int.max) }
            .prefix(3)
            .map(\.name)
            .filter { !$0.isEmpty }
    }

    /// "Aired <date> · <cast>", resolved when shown so a cached enrichment
    /// follows a language change.
    func detailLine(locale: Locale) -> String? {
        var parts: [String] = []
        // Uses the detail screens' calendar-date formatting, so the server's
        // `yyyy-MM-dd` air date shows the same day in every time zone.
        if let airDateText = DetailDateFormatting.abbreviatedDate(airDate, locale: locale) {
            parts.append(AppLanguage.string(.homeAiredOn(airDateText), locale: locale))
        }
        if !castNames.isEmpty {
            parts.append(castNames.joined(separator: ", "))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Debounce model

/// Focused-card → marquee state shared by the tvOS Home and library
/// Browse landings. Rows report card focus immediately; the marquee text
/// and cached metadata follow on the same frame, while the backdrop swaps
/// after focus rests (320 ms on Apple TV HD, 150 ms elsewhere).
/// While focus is in chrome the last
/// previewed item is retained — rows never report focus loss, only focus
/// gain.
@Observable
@MainActor
final class TVFocusMarqueeModel {
    let libraryId: Int?

    /// Let the HD finish the visible scroll before fetching the next hero.
    /// Text and cached metadata still follow the remote immediately.
    static let artworkRestMilliseconds = AppleDecodeCapabilities.isAppleTVHD
        ? SiloTheme.Skyline.marqueeBackdropHoldCapMilliseconds
        : SiloTheme.Skyline.marqueeRestDebounceMilliseconds

    init(libraryId: Int? = nil) {
        self.libraryId = libraryId
    }

    /// Foreground text and cached metadata follow focus immediately.
    private(set) var content: TVMarqueeContent?
    /// Detail backfill (§9: air date, cast) for the displayed content.
    /// Uses cached detail immediately; `nil` while an uncached fetch runs.
    private(set) var enrichment: TVMarqueeEnrichment?
    /// Color washes behind the backdrop, sampled per displayed backdrop via
    /// HeroBackdropPalette.
    private(set) var tints: HeroBackdropPalette.Tints = .flat(.siloBackground)

    /// Backdrop art for the root hero. Episodes need their detail-level series
    /// backdrop unless the card already carries it, and any item missing a
    /// section backdrop gets one chance to
    /// obtain the real backdrop from detail. While that request is in flight
    /// the hero stays artwork-free instead of flashing the poster. Poster/still
    /// fallback is used only after detail confirms no backdrop exists (or for
    /// previews without a content id, which have no detail lookup).
    private var resolvedArtwork: TVHeroArtwork? {
        guard let content else { return nil }
        let hidesEnrichedBackdrop = content.protectsEpisodeImages && enrichment?.backdropIsEpisodeStill != false
        return TVHeroArtworkResolver.resolve(
            sectionBackdrop: TVHeroArtwork(
                url: content.backdropUrl,
                thumbhash: content.backdropThumbhash
            ),
            fallback: fallbackArtwork(for: content),
            prefersEnrichedBackdrop: (content.isEpisode && !content.backdropIsSeriesArtwork)
                || content.backdropUrl?.isEmpty != false,
            canLoadEnrichment: content.contentId != nil,
            enrichmentState: enrichmentState,
            enrichedBackdrop: TVHeroArtwork(
                url: hidesEnrichedBackdrop ? nil : enrichment?.backdropUrl,
                thumbhash: hidesEnrichedBackdrop ? nil : enrichment?.backdropThumbhash
            )
        )
    }

    /// The poster that stands in for a missing backdrop. A framed cover
    /// prefers detail's sharper poster; the hero only falls back once detail
    /// has answered, so this never swaps one cover for another on screen.
    private func fallbackArtwork(for content: TVMarqueeContent) -> TVHeroArtwork? {
        guard let aspect = content.fallbackArtworkAspect else {
            return TVHeroArtwork(url: content.fallbackArtworkUrl, thumbhash: content.fallbackArtworkThumbhash)
        }
        if let detailPoster = TVHeroArtwork(
            url: enrichment?.posterUrl,
            thumbhash: enrichment?.posterThumbhash,
            coverAspect: aspect
        ) {
            return detailPoster
        }
        return TVHeroArtwork(
            url: content.fallbackArtworkUrl,
            thumbhash: content.fallbackArtworkThumbhash,
            coverAspect: aspect
        )
    }

    private var displayedArtwork: TVHeroArtwork?
    var backdropURL: String? { displayedArtwork?.url }
    /// Non-nil when the hero shows a framed cover rather than a backdrop.
    var backdropCoverAspect: MediaCardAspect? { displayedArtwork?.coverAspect }

    var backdropThumbhash: String? { displayedArtwork?.thumbhash }

    private var backdropTask: Task<Void, Never>?
    private var tintTask: Task<Void, Never>?
    private var enrichTask: Task<Void, Never>?
    /// Decodes a held backdrop (and samples its tint) while the row band is
    /// still scrolling, so releasing the hold is a memory-cache hit.
    private var backdropWarmTask: Task<Void, Never>?
    private var warmedDeferredBackdropURL: String?
    /// Neighbour backdrops queued by `preview`, warmed once focus rests.
    private var pendingNeighborBackdropURLs: [String] = []
    /// The content whose backdrop may be shown. `nil` while a previewed
    /// selection has not rested yet, so enrichment landing early cannot
    /// swap the backdrop before focus rests.
    private var backdropContentID: String?
    /// False while the feed is offscreen; every entry point is a no-op then.
    private var isActive = true
    /// True while the host's row band is mid-scroll. Swapping the large
    /// composited backdrop during the row-change animation competes with it
    /// for GPU time, so the swap waits for the scroll to settle.
    private var isBackdropDeferred = false
    private var hasDeferredBackdropUpdate = false
    /// Releases a held swap once the visible row animation has had time to
    /// finish. The band's scroll phase can stay non-idle for over a second
    /// after a single row move, long after the motion the hold protects.
    private var backdropHoldCapTask: Task<Void, Never>?
    /// True once the cap has elapsed for the current row move, so a swap
    /// that becomes ready afterwards (episode backdrop from detail) applies
    /// at once instead of waiting for the scroll phase to report idle.
    private var backdropHoldCapElapsed = false
    private var enrichmentState: TVHeroEnrichmentState = .notStarted
    private var lastSampledTintURL: String?
    /// Per-item enrichment cache so scrubbing back over a row never
    /// refetches details.
    private var enrichmentCache: [String: TVMarqueeEnrichment] = [:]

    /// Cold-entry seed: display a candidate immediately, skipping the rest
    /// debounce, so the page's first frame already carries a backdrop
    /// instead of fading one in after focus settles. Only applies before
    /// anything has displayed — later calls are no-ops and the focus-driven
    /// `preview` path stays authoritative.
    func seed(_ candidate: TVMarqueeContent) {
        guard isActive, content == nil else { return }
        content = candidate
        restImmediately(on: candidate)
    }

    /// The selected card was removed from the feed. Cancel its pending
    /// work before allowing the feed to seed a replacement.
    func clearSelection() {
        let wasActive = isActive
        suspend()
        content = nil
        enrichment = nil
        enrichmentState = .notStarted
        displayedArtwork = nil
        tints = .flat(.siloBackground)
        pendingNeighborBackdropURLs = []
        if wasActive { resume() }
    }

    /// Swap in a rebuilt copy of the displayed selection, for example after
    /// the spoiler switches load or change. The debounce, the rested
    /// backdrop gate, and enrichment carry over; only the presentation
    /// (synopsis, section artwork) changes. A candidate for any other
    /// selection is ignored.
    func replaceContent(_ candidate: TVMarqueeContent) {
        guard let content, content.id == candidate.id, content != candidate else { return }
        self.content = candidate
        // A refresh can name a different library for the same card; its
        // detail is then another read, held to the same rest debounce as a
        // focus move. A suspended marquee warms it in `resume`.
        if isActive, candidate.libraryId != content.libraryId {
            loadEnrichment(for: candidate, deferNetwork: true)
        }
        updateBackdropIfReady()
    }

    /// Keep foreground information responsive while rapid focus movement
    /// leaves the existing backdrop still. A rested selection replaces
    /// the large composited image and starts sampling its palette.
    ///
    /// `neighborBackdropURLs` are the backdrops of the cards on either side
    /// of the candidate in its row. Once the candidate rests their bytes are
    /// pulled into the disk cache at low priority so the user's most likely
    /// next stop skips the network round trip and only pays one decode.
    func preview(_ candidate: TVMarqueeContent, neighborBackdropURLs: [String] = []) {
        guard isActive, candidate != content else { return }
        // A row change is one discrete move whose scroll already holds the
        // visible swap, so the rest gate would only delay the warm-up. The
        // band's scroll phase lingers non-idle after the move, so a Left/
        // Right roll inside the new row must still see the rest gate: only
        // a change of row identity counts, never the display title, which
        // adjacent sections may share.
        let isRowChange = isBackdropDeferred
            && candidate.rowId != nil
            && candidate.rowId != content?.rowId
        cancelBackdropWork()
        content = candidate
        pendingNeighborBackdropURLs = neighborBackdropURLs
        if isRowChange {
            restForRowChange(on: candidate)
            return
        }
        loadEnrichment(for: candidate, deferNetwork: true)
        backdropTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.artworkRestMilliseconds))
            guard !Task.isCancelled, let self,
                  self.isActive, let content = self.content,
                  content.id == candidate.id else { return }
            self.rest(on: content)
        }
    }

    /// The row band's scroll is the gate for `candidate`: restart the hold
    /// cap for this move, start enrichment without the network debounce
    /// (episode backdrops resolve from detail, so until it starts there is
    /// nothing to warm), and rest immediately.
    private func restForRowChange(on candidate: TVMarqueeContent) {
        armBackdropHoldCap()
        loadEnrichment(for: candidate, deferNetwork: false)
        rest(on: candidate)
    }

    /// Focus has settled on `candidate`: allow its backdrop through and
    /// warm the cards beside it.
    private func rest(on candidate: TVMarqueeContent) {
        backdropTask?.cancel()
        backdropTask = nil
        backdropContentID = candidate.id
        updateBackdropIfReady()
        PosterImageCache.warmNeighborBackdrops(pendingNeighborBackdropURLs)
        pendingNeighborBackdropURLs = []
    }

    /// Feed left the screen: stop every in-flight task and warmup. `content`
    /// is kept so `resume` can restore the same selection.
    func suspend() {
        isActive = false
        // Drop any hold left over from an in-flight scroll. The feed can
        // disappear mid-scroll without ever reporting `.idle`, and a feed
        // that comes back already at rest has no phase change to release the
        // hold — `resume` would then pin the restored selection behind the
        // previous artwork until the user scrolled the band again.
        isBackdropDeferred = false
        hasDeferredBackdropUpdate = false
        backdropHoldCapTask?.cancel()
        backdropHoldCapTask = nil
        backdropHoldCapElapsed = false
        PosterImageCache.cancelNeighborBackdropWarmup()
        cancelBackdropWork()
        enrichTask?.cancel()
        enrichTask = nil
    }

    /// Feed is back on screen: show the retained selection without waiting
    /// for a fresh focus report or the rest debounce.
    func resume() {
        guard !isActive else { return }
        isActive = true
        guard let content else { return }
        restImmediately(on: content)
    }

    /// Treat `candidate` as already rested: point the backdrop at it, then
    /// load enrichment (which may itself complete the backdrop synchronously
    /// from cache) and apply whatever artwork is resolvable now.
    private func restImmediately(on candidate: TVMarqueeContent) {
        backdropContentID = candidate.id
        loadEnrichment(for: candidate)
        updateBackdropIfReady()
    }

    /// Cancel the pending rest and palette work and forget which content
    /// the backdrop belongs to. The displayed artwork itself stays put.
    private func cancelBackdropWork() {
        backdropTask?.cancel()
        tintTask?.cancel()
        backdropWarmTask?.cancel()
        backdropTask = nil
        tintTask = nil
        backdropWarmTask = nil
        warmedDeferredBackdropURL = nil
        backdropContentID = nil
        lastSampledTintURL = nil
    }

    /// Hold backdrop swaps while `deferred` is true; the latest pending swap
    /// applies as soon as the hold is released.
    func setBackdropDeferred(_ deferred: Bool) {
        // On the HD both axes use the same rest timer. A row change must
        // not bypass it and start a decode and hierarchy fetch mid-scroll.
        guard !AppleDecodeCapabilities.isAppleTVHD else { return }
        guard isBackdropDeferred != deferred else { return }
        isBackdropDeferred = deferred
        if deferred {
            armBackdropHoldCap()
            // The scroll started after the focus report: the row band is
            // now the gate, so stop waiting out the rest debounce and the
            // enrichment debounce, and begin warming the new backdrop
            // while the band animates.
            if backdropTask != nil, let content { restForRowChange(on: content) }
        } else {
            backdropHoldCapTask?.cancel()
            backdropHoldCapTask = nil
            backdropHoldCapElapsed = false
            releaseDeferredBackdrop()
        }
    }

    /// Restart the hold cap for a new row move. The scroll phase can stay
    /// non-idle across several quick moves, so the cap is per move rather
    /// than per scroll.
    private func armBackdropHoldCap() {
        backdropHoldCapTask?.cancel()
        backdropHoldCapElapsed = false
        backdropHoldCapTask = Task { [weak self] in
            try? await Task.sleep(
                for: .milliseconds(SiloTheme.Skyline.marqueeBackdropHoldCapMilliseconds)
            )
            guard !Task.isCancelled, let self, self.isBackdropDeferred else { return }
            self.backdropHoldCapElapsed = true
            self.releaseDeferredBackdrop()
        }
    }

    /// Apply the latest held swap, if any. Safe while the hold is still set:
    /// a later update during the same scroll is held again until the phase
    /// change or the next cap.
    private func releaseDeferredBackdrop() {
        guard hasDeferredBackdropUpdate else { return }
        hasDeferredBackdropUpdate = false
        updateBackdropIfReady(ignoringHold: true)
    }

    private func updateBackdropIfReady(ignoringHold: Bool = false) {
        guard isActive, let content, backdropContentID == content.id else { return }
        if isBackdropDeferred, !ignoringHold, !backdropHoldCapElapsed {
            hasDeferredBackdropUpdate = true
            warmDeferredBackdrop()
            return
        }
        if let artwork = resolvedArtwork {
            displayedArtwork = artwork
            sampleTintIfNeeded(for: artwork.url)
        } else if enrichmentState.permitsFallback {
            displayedArtwork = nil
            tints = .flat(.siloBackground)
            tintTask?.cancel()
            lastSampledTintURL = nil
        }
    }

    /// The hold only exists to keep the crossfade's compositing out of the
    /// row-change animation. The expensive half of a swap — the fetch, the
    /// hero-size decode, and the palette sample — runs on the pipeline's
    /// background queues, so start it now instead of after the scroll
    /// settles. When the hold lifts the swap reads both from memory and the
    /// crossfade begins on the same frame. Row changes are single moves, so
    /// this is at most one warm per rested row change.
    private func warmDeferredBackdrop() {
        guard let artwork = resolvedArtwork,
              artwork.url != displayedArtwork?.url,
              artwork.url != warmedDeferredBackdropURL,
              let url = URL(string: artwork.url) else { return }
        warmedDeferredBackdropURL = artwork.url
        backdropWarmTask?.cancel()
        backdropWarmTask = Task {
            await PosterImageCache.warmHeroBackdrop(url)
        }
    }

    private static func waitForEnrichmentRest(_ deferred: Bool) async -> Bool {
        if deferred {
            try? await Task.sleep(for: .milliseconds(artworkRestMilliseconds))
        }
        return !Task.isCancelled
    }

    /// The §9 backfill: fields the section payload doesn't carry (air
    /// date, cast) come from the item-detail endpoint after the marquee
    /// has already displayed — never blocking it and cached per item.
    /// Cached detail applies synchronously; with `deferNetwork` any network
    /// work waits out the rest debounce so a roll across a row requests
    /// nothing.
    private func loadEnrichment(for candidate: TVMarqueeContent, deferNetwork: Bool = false) {
        enrichTask?.cancel()
        guard let contentId = candidate.contentId else {
            enrichment = nil
            enrichmentState = .completed
            return
        }
        // The card opens in its row's library, so warm that detail.
        let libraryId = candidate.libraryId
        let cacheKey = CacheKey.itemDetail(contentId, libraryId: libraryId)
        if let cached = enrichmentCache[cacheKey] {
            enrichment = cached
            enrichmentState = .completed
            updateBackdropIfReady()
            // The earlier hierarchy warmup may have been cancelled when focus
            // moved away after detail enrichment completed. A cached marquee
            // hit must therefore re-arm only the missing cache pieces.
            enrichTask = Task { [libraryId] in
                guard await Self.waitForEnrichmentRest(deferNetwork) else { return }
                async let seriesContextWarmup: Void = Self.warmSeriesContext(for: candidate, libraryId: libraryId)
                if candidate.prefersLastUsedPlaybackMetadata {
                    _ = await TVContinueWatchingPlaybackMetadataStore.shared.load(
                        contentId: contentId,
                        progressUpdatedAt: candidate.progressUpdatedAt,
                        baseOverlayData: candidate.baseOverlayData,
                        libraryId: libraryId
                    )
                }
                await seriesContextWarmup
            }
            return
        }

        // For You prewarms the two visible rows. Consume that shared detail
        // cache synchronously so rating/runtime/logo-adjacent metadata paints
        // on the first focused frame instead of repeating the same request.
        if !candidate.prefersLastUsedPlaybackMetadata,
           let cachedDetail: ItemDetail = ResponseCache.shared.get(cacheKey) {
            let cached = TVMarqueeEnrichment(detail: cachedDetail)
            enrichmentCache[cacheKey] = cached
            enrichment = cached
            enrichmentState = .completed
            updateBackdropIfReady()
            enrichTask = Task { [libraryId] in
                guard await Self.waitForEnrichmentRest(deferNetwork) else { return }
                await Self.warmSeriesContext(for: candidate, libraryId: libraryId)
            }
            return
        }

        enrichment = nil
        enrichmentState = .loading
        enrichTask = Task { [weak self, libraryId] in
            guard await Self.waitForEnrichmentRest(deferNetwork) else { return }
            // Movie detail needs only the catalog request below. Series detail
            // also needs seasons + one episode page, so warm that independent
            // structure concurrently instead of starting it after navigation.
            // Continue Watching episodes warm the same parent context.
            async let seriesContextWarmup: Void = Self.warmSeriesContext(for: candidate, libraryId: libraryId)
            let fetchedDetail: ItemDetail?
            if candidate.prefersLastUsedPlaybackMetadata {
                fetchedDetail = await TVContinueWatchingPlaybackMetadataStore.shared.load(
                    contentId: contentId,
                    progressUpdatedAt: candidate.progressUpdatedAt,
                    baseOverlayData: candidate.baseOverlayData,
                    libraryId: libraryId
                )
            } else {
                fetchedDetail = try? await MetadataRequestPool.shared.itemDetail(
                    contentId: contentId,
                    libraryId: libraryId
                )
            }

            if let detail = fetchedDetail {
                guard !Task.isCancelled, let self else { return }
                // The marquee already paid for the same catalog request the
                // detail route needs. Keep the complete payload—not only the
                // tiny marquee projection—so pressing Select after resting on
                // a card opens the approved detail layout immediately.
                ResponseCache.shared.set(detail, for: cacheKey)
                let enrichment = TVMarqueeEnrichment(detail: detail)
                self.enrichmentCache[cacheKey] = enrichment
                if self.content?.contentId == contentId {
                    self.enrichment = enrichment
                    self.enrichmentState = .completed
                    self.updateBackdropIfReady()
                }
            } else {
                guard !Task.isCancelled, let self,
                      self.content?.contentId == contentId else { return }
                self.enrichment = nil
                self.enrichmentState = .failed
                self.updateBackdropIfReady()
            }

            await seriesContextWarmup
        }
    }

    /// Warm only the hierarchy required to paint the first usable Series
    /// frame. The selected season mirrors `ItemDetailViewModel` exactly; all
    /// results land in its existing response cache and are still refreshed by
    /// the detail screen after navigation.
    private static func warmSeriesContext(for candidate: TVMarqueeContent, libraryId: Int?) async {
        guard let seriesId = candidate.seriesContextId, !seriesId.isEmpty else { return }

        async let parentDetailWarmup: Void = warmParentSeriesDetail(
            seriesId: seriesId,
            itemContentId: candidate.contentId,
            libraryId: libraryId
        )
        async let hierarchyWarmup: Void = warmSeriesHierarchy(
            seriesId: seriesId,
            seasonNumber: candidate.seriesContextSeasonNumber,
            libraryId: libraryId
        )
        _ = await (parentDetailWarmup, hierarchyWarmup)
    }

    private static func warmParentSeriesDetail(
        seriesId: String,
        itemContentId: String?,
        libraryId: Int?
    ) async {
        let cached: ItemDetail? = ResponseCache.shared.get(CacheKey.itemDetail(seriesId, libraryId: libraryId))
        guard itemContentId != seriesId,
              cached == nil,
              let detail = try? await MetadataRequestPool.shared.itemDetail(contentId: seriesId, libraryId: libraryId),
              !Task.isCancelled else { return }
        ResponseCache.shared.set(detail, for: CacheKey.itemDetail(seriesId, libraryId: libraryId))
    }

    private static func warmSeriesHierarchy(
        seriesId: String,
        seasonNumber: Int?,
        libraryId: Int?
    ) async {
        let seasonsResponse: SeasonsResponse
        if let cached: SeasonsResponse = ResponseCache.shared.get(
            CacheKey.itemSeasons(seriesId, libraryId: libraryId)
        ) {
            seasonsResponse = cached
        } else {
            // Warms the series detail's cache, so it reads the posters too.
            guard let fetched = try? await MetadataRequestPool.shared.seasons(
                seriesId: seriesId, libraryId: libraryId, posters: true
            ),
                  !Task.isCancelled else { return }
            ResponseCache.shared.set(fetched, for: CacheKey.itemSeasons(seriesId, libraryId: libraryId))
            seasonsResponse = fetched
        }

        let seasons = seasonsResponse.seasons.sortedForDisplay()
        let targetSeason = seasonNumber.flatMap { number in
            seasons.first(where: { $0.seasonNumber == number })
        } ?? seasons.preferredResumeSeason()
        guard let targetSeason else { return }

        let episodesKey = CacheKey.itemEpisodes(
            seriesId: seriesId,
            seasonNumber: targetSeason.seasonNumber,
            libraryId: libraryId
        )
        // Fetch only the episode list. Prefetching stills here would pile up
        // image requests for series the user has already scrolled past.
        let cachedEpisodes: EpisodesResponse? = ResponseCache.shared.get(episodesKey)
        guard cachedEpisodes == nil else { return }
        guard let fetched = try? await MetadataRequestPool.shared.episodes(
            seriesId: seriesId,
            seasonNumber: targetSeason.seasonNumber,
            libraryId: libraryId
        ), !Task.isCancelled else { return }
        ResponseCache.shared.set(fetched, for: episodesKey)
    }

    private func sampleTintIfNeeded(for urlString: String?) {
        guard let urlString, !urlString.isEmpty, let url = URL(string: urlString) else { return }
        guard urlString != lastSampledTintURL else { return }

        lastSampledTintURL = urlString
        tintTask?.cancel()
        // A previously-sampled tint (startup prefetch, earlier focus visit)
        // applies synchronously, so a cold-entry seed paints the wash on the
        // same frame as the backdrop.
        if let cached = HeroBackdropPalette.cachedTints(for: url) {
            tints = cached
            return
        }

        tintTask = Task { [weak self] in
            let sampled = await HeroBackdropPalette.tints(for: url)
            guard !Task.isCancelled, let self, self.backdropURL == urlString else { return }
            guard let sampled else {
                if self.lastSampledTintURL == urlString {
                    self.lastSampledTintURL = nil
                }
                return
            }
            self.tints = sampled
        }
    }
}

// MARK: - Marquee view

/// Passive billboard anchored bottom-left on Home and the library Browse
/// landings (§5.4/§5.5): always previews the card the user is focused on, never
/// participates in focus and has no buttons. Foreground changes are immediate;
/// the backdrop animates separately. VoiceOver exposes a polite, non-interrupting
/// description of the focused item.
struct TVFocusMarquee: View {
    @Environment(\.locale) private var locale
    enum Scale {
        /// Home — full-bleed scale (title 84), anchored bottom-left above
        /// the row band.
        case home
        /// Library landing — compact spotlight scale (title 66) so the block
        /// clears the pill row while sitting just above row 1.
        case library

        var bottomInset: CGFloat {
            switch self {
            case .home: SiloTheme.Skyline.marqueeBottomInsetHome
            case .library: SiloTheme.Skyline.marqueeBottomInsetLibrary
            }
        }

        var titleSize: CGFloat {
            switch self {
            case .home: SiloTheme.Skyline.marqueeTitleSizeHome
            case .library: SiloTheme.Skyline.marqueeTitleSizeLibrary
            }
        }

        var metaSize: CGFloat {
            switch self {
            case .home: SiloTheme.Skyline.marqueeMetaSizeHome
            case .library: SiloTheme.Skyline.marqueeMetaSizeLibrary
            }
        }

        /// Logo art height cap — the 2-line text-title equivalent for the
        /// scale, so a logo never pushes the block past the row slot.
        var logoMaxHeight: CGFloat {
            switch self {
            case .home: SiloTheme.Skyline.marqueeLogoMaxHeightHome
            case .library: SiloTheme.Skyline.marqueeLogoMaxHeightLibrary
            }
        }
    }

    let content: TVMarqueeContent?
    var enrichment: TVMarqueeEnrichment? = nil
    let scale: Scale

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let content {
                TVMarqueeBlock(
                    content: content,
                    enrichment: enrichment,
                    badgeOverride: playbackBadgeOverride(for: content),
                    scale: scale
                )
                    .id(content.id)
                    .transition(.identity)
            }
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: .bottomLeading
        )
        .padding(.leading, SiloTheme.Skyline.safeAreaX)
        .padding(.bottom, scale.bottomInset)
        .ignoresSafeArea(edges: [.top, .horizontal])
        .allowsHitTesting(false)
        .focusEffectDisabled()
        // Cached foreground content should replace the previous selection
        // immediately; only the separate backdrop owns a crossfade.
        .transaction { $0.animation = nil }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
        .accessibilityAddTraits(.updatesFrequently)
        .task(id: content?.id) {
            guard content != nil, UIAccessibility.isVoiceOverRunning else { return }
            try? await Task.sleep(for: .milliseconds(SiloTheme.Skyline.marqueeRestDebounceMilliseconds))
            guard !Task.isCancelled else { return }
            announce()
        }
    }

    private var accessibilityDescription: String {
        guard let content else { return "" }
        let rating = content.contentRatingBadge ?? enrichment?.contentRatingBadge ?? ""
        let fallbackRuntime = content.runtimeText == nil
            ? (enrichment?.runtimeText ?? "")
            : ""
        let requestStatus: String = content.requestStatusText ?? content.requestProgress?.longLabel ?? ""
        // Built in typed steps: one long `+` chain of optionals and literals
        // exceeds the type checker's time limit on CI.
        var parts: [String] = [content.eyebrow, content.title, rating]
        parts += content.metaParts
        parts.append(fallbackRuntime)
        parts.append(content.rating?.accessibilityText ?? "")
        parts += content.trailingMetaParts
        parts.append(content.synopsis ?? "")
        parts.append(content.translationStatus?.text ?? "")
        parts.append(enrichment?.detailLine(locale: locale) ?? "")
        parts.append(requestStatus)
        return parts
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    private func playbackBadgeOverride(for content: TVMarqueeContent) -> [String]? {
        guard content.prefersLastUsedPlaybackMetadata,
              let presentation = TVContinueWatchingPlaybackMetadataStore.shared.presentation(
                  for: content.contentId,
                  libraryId: content.libraryId
              ) else {
            return nil
        }
        guard !presentation.badges.isEmpty else { return nil }
        return presentation.badges
    }

    /// Polite live region: queue a low-priority announcement that never
    /// interrupts in-progress speech while the user scrubs a row.
    private func announce() {
        var message = AttributedString(accessibilityDescription)
        message.accessibilitySpeechAnnouncementPriority = .low
        AccessibilityNotification.Announcement(message).post()
    }
}

// MARK: - Content block

/// One marquee frame: title (text first; cached logo art may swap in),
/// identity line, synopsis, enrichment, request status, then technical
/// badges. The parent keys identity on the content id, so each selection
/// owns its logo task.
private struct TVMarqueeBlock: View {
    @Environment(\.locale) private var locale
    let content: TVMarqueeContent
    var enrichment: TVMarqueeEnrichment? = nil
    var badgeOverride: [String]? = nil
    let scale: TVFocusMarquee.Scale

    /// Server logo art, swapped in only once decoded — the text title
    /// renders immediately while an uncached logo loads.
    @State private var logoImage: UIImage?
    /// When the text title wraps to two lines the synopsis drops to one
    /// (§5.4) so the block never collides with row 1.
    @State private var titleWrapsTwoLines = false

    init(
        content: TVMarqueeContent,
        enrichment: TVMarqueeEnrichment? = nil,
        badgeOverride: [String]? = nil,
        scale: TVFocusMarquee.Scale
    ) {
        self.content = content
        self.enrichment = enrichment
        self.badgeOverride = badgeOverride
        self.scale = scale
        // A prefetched logo should be on the block's very first frame —
        // waiting for onAppear paints one frame of text title first, which
        // reads as a flash on cold entry. Synchronous memory-cache lookup.
        if TitleArtPreferences.shared.showsTitleArt,
           let logoUrl = content.logoUrl, !logoUrl.isEmpty,
           let url = URL(string: logoUrl),
           let cached = ImagePipeline.shared.cache[PosterImageCache.titleLogoRequest(for: url)] {
            _logoImage = State(initialValue: cached.image)
        }
    }

    /// The logo actually on screen: none while the profile has title art off
    /// on this device (`ui.title_art`), whatever is cached.
    private var shownLogo: UIImage? {
        TitleArtPreferences.shared.showsTitleArt ? logoImage : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            titleSlot

            metaLine

            if let synopsis = content.synopsis, !synopsis.isEmpty {
                Text(synopsis)
                    .font(.system(size: SiloTheme.Skyline.marqueeSynopsisSize, weight: .regular))
                    .lineSpacing(6)
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(synopsisLineLimit)
                    .frame(maxWidth: SiloTheme.Skyline.marqueeSynopsisMaxWidth, alignment: .leading)
                    .opacity(content.translationStatus == .translating ? 0.5 : 1)
            }

            detailLine

            requestStatusLine

            badgeLine
        }
        .frame(maxWidth: SiloTheme.Skyline.marqueeContentWidth, alignment: .leading)
        // Re-run when the profile turns title art back on; turning it off
        // cancels a fetch in flight, and `shownLogo` hides any cached art.
        .task(id: TitleArtPreferences.shared.showsTitleArt) { await loadLogo() }
    }

    @ViewBuilder
    private var requestStatusLine: some View {
        if let progress = content.requestProgress {
            HStack(spacing: 22) {
                RequestStatusLabel(
                    progress: progress,
                    text: content.requestStatusText,
                    font: .system(size: 22, weight: .semibold),
                    color: .siloOnSurface
                )
                .fixedSize()
                RequestStageTrack(progress: progress)
                    .frame(width: 240)
            }
            .padding(.top, 4)
        }
    }

    /// Synopsis line budget. The library scale anchors a taller block lower,
    /// so it caps at two lines to clear the Browse pill row; Home affords
    /// three. A shown logo (or a wrapped title) fills part of the budget and
    /// drops one line either way.
    private var synopsisLineLimit: Int {
        let cap: Int
        switch scale {
        case .home: cap = 3
        case .library: cap = 2
        }
        return (titleWrapsTwoLines || shownLogo != nil) ? min(cap, 2) : cap
    }

    /// Air date + top-billed cast (§9 backfill). For any item that can
    /// enrich (has a contentId) an invisible one-line sizer always holds the
    /// row's height, and the real line appears in an overlay on top of it.
    /// Because the overlay never contributes to layout, the bottom-anchored
    /// block can't reflow when the async detail lands — the text above stays
    /// put. Previews without a content id never enrich, so they reserve nothing.
    @ViewBuilder
    private var detailLine: some View {
        if content.contentId != nil {
            Text(verbatim: "Ag") // i18n-ignore: invisible line-height probe
                .font(.system(size: scale.metaSize, weight: .medium))
                .lineLimit(1)
                .opacity(0)
                .frame(maxWidth: SiloTheme.Skyline.marqueeSynopsisMaxWidth, alignment: .leading)
                .overlay(alignment: .leading) {
                    // The translation status leads the line rather than adding
                    // one, so the bottom-anchored block keeps its height.
                    HStack(spacing: 18) {
                        if let status = content.translationStatus {
                            DescriptionTranslationStatusLabel(status: status, fontSize: scale.metaSize * 0.85)
                                .fixedSize()
                        }
                        if let line = enrichment?.detailLine(locale: locale), !line.isEmpty {
                            Text(line)
                                .font(.system(size: scale.metaSize, weight: .medium))
                                .foregroundStyle(Color.siloOnSurface.opacity(0.5))
                                .lineLimit(1)
                                .transition(.identity)
                        }
                    }
                    .frame(maxWidth: SiloTheme.Skyline.marqueeSynopsisMaxWidth, alignment: .leading)
                }
        }
    }

    @ViewBuilder
    private var titleSlot: some View {
        if let logoImage = shownLogo {
            Image(uiImage: logoImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(
                    maxWidth: SiloTheme.Skyline.marqueeLogoMaxWidth,
                    maxHeight: scale.logoMaxHeight,
                    alignment: .leading
                )
                .transition(.identity)
                .accessibilityHidden(true)
        } else {
            Text(content.title)
                .font(.system(size: scale.titleSize, weight: .heavy).leading(.tight))
                .foregroundStyle(.white)
                .lineLimit(2)
                .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    titleWrapsTwoLines = height > scale.titleSize * 1.4
                }
        }
    }

    @ViewBuilder
    private var metaLine: some View {
        if content.contentId != nil || hasMetaText {
            HStack(spacing: 10) {
                if let contentRatingBadge = displayedContentRatingBadge {
                    badgeChip(contentRatingBadge)
                        .fixedSize(horizontal: true, vertical: false)
                }

                if hasMetaText {
                    metaText
                }
            }
            // Keep the line's height stable when a rating arrives, while its
            // natural width leaves only the stack spacing before the text.
            .frame(height: 27, alignment: .leading)
            .frame(
                maxWidth: SiloTheme.Skyline.marqueeSynopsisMaxWidth,
                alignment: .leading
            )
        }
    }

    private var hasMetaText: Bool {
        !displayedMetaParts.isEmpty || content.rating != nil || !content.trailingMetaParts.isEmpty
    }

    /// `year · genre · runtime · IMDb 7.8 · 23 min left`. The rating keeps
    /// its full width; the text around it truncates first.
    private var metaText: some View {
        let lead = displayedMetaParts
        let trailing = content.trailingMetaParts
        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            if !lead.isEmpty {
                Text(lead.joined(separator: " · "))
            }
            if let rating = content.rating {
                if !lead.isEmpty { Text(" · ") }
                RatingEntryView(rating: rating, size: scale.metaSize)
            }
            if !trailing.isEmpty {
                if !lead.isEmpty || content.rating != nil { Text(" · ") }
                Text(trailing.joined(separator: " · "))
            }
        }
        .font(.system(size: scale.metaSize, weight: .medium))
        .foregroundStyle(Color.siloSecondaryText)
        .lineLimit(1)
    }

    private var displayedMetaParts: [String] {
        var parts = content.metaParts
        if content.runtimeText == nil,
           let fallbackRuntime = enrichment?.runtimeText {
            parts.insert(
                fallbackRuntime,
                at: min(content.runtimeMetaIndex, parts.count)
            )
        }
        return parts
    }

    /// Use the section value immediately when available, then fill omissions
    /// from the same cached item-detail request that supplies cast/backdrop.
    private var displayedContentRatingBadge: String? {
        content.contentRatingBadge ?? enrichment?.contentRatingBadge
    }

    /// Technical capabilities sit below the async aired/cast line. Content
    /// ratings consistently lead the identity line above, matching Continue
    /// Watching across Home, Movies, and Series.
    /// Every media item reserves the same slot, so saved-file enrichment can
    /// update the labels without moving the Home marquee or its first row.
    @ViewBuilder
    private var badgeLine: some View {
        if content.contentId != nil {
            HStack(spacing: 10) {
                ForEach(displayedBadges, id: \.self) { badge in
                    badgeChip(badge)
                }
            }
            .frame(height: 27, alignment: .leading)
        }
    }

    private var displayedBadges: [String] {
        badgeOverride ?? content.badges
    }

    private func badgeChip(_ label: String) -> some View {
        Text(label)
            .font(.system(size: SiloTheme.Skyline.marqueeBadgeSize, weight: .semibold))
            .tracking(SiloTheme.Skyline.marqueeBadgeSize * 0.08)
            .foregroundStyle(Color.white.opacity(0.92))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.siloChromeRestingFill)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
            }
    }

    // MARK: Logo swap-in

    /// `init` already applied a memory-cached logo. Otherwise fetch at normal
    /// priority and swap in whenever it lands: this is the focused title, so
    /// it should not sit behind speculative poster/backdrop work in the
    /// pipeline. The text title is never delayed, and nothing is fetched
    /// while the profile has title art off.
    private func loadLogo() async {
        guard TitleArtPreferences.shared.showsTitleArt,
              logoImage == nil,
              let logoUrl = content.logoUrl, !logoUrl.isEmpty,
              let url = URL(string: logoUrl) else {
            return
        }
        if AppleDecodeCapabilities.isAppleTVHD {
            do { try await Task.sleep(for: .milliseconds(TVFocusMarqueeModel.artworkRestMilliseconds)) }
            catch { return }
        }
        let request = PosterImageCache.titleLogoRequest(for: url)
        if let image = try? await ImagePipeline.shared.image(for: request) {
            logoImage = image
        }
    }
}
#endif
