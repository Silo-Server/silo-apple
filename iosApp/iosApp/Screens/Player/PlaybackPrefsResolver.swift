//
//  PlaybackPrefsResolver.swift
//  Silo (iOS + tvOS)
//
//  Pure resolution logic that turns the server-provided
//  `effective_subtitle_*` fields (carried on `WatchDetail`) into a
//  concrete subtitle-track selection once FFmpeg has reported the
//  available tracks. No I/O, no actor isolation — testable in
//  isolation from the player.
//
//  Audio resolution is *not* done here: the server's `/playback/start`
//  endpoint already picks an audio track based on per-series and
//  per-library prefs and returns it as `session.audioTrackIndex`.
//  PlayerViewModel feeds that index in as `pendingAudioFfIndex` and
//  the existing pending-match path applies it.
//

import Foundation

enum SubtitleAutoSelection: Equatable {
    /// The file has no known tracks, or none in the preferred language.
    /// Caller should leave the subtitle slot however the player started it.
    case noChange
    /// User wants subs disabled for this content.
    case disable
    /// Auto-select this track from the list.
    case select(PlayerTrack)
}

struct SubtitleAutoResolver {

    struct Inputs {
        /// `subtitle_language` cascaded down to this content. `nil`, empty
        /// (a language set back to None) and `und` all mean no language.
        let preferredLanguage: String?
        /// `subtitle_fallback_language` from the cascade: tried when the file
        /// has no playable track in `preferredLanguage`, or only forced ones.
        /// Unlike `additionalPreferredLanguages`, it never competes with a
        /// full track in the preferred language.
        let fallbackLanguage: String?
        /// Additional ordered language fallbacks. Used by Apple's caption
        /// profile, which exposes a stack rather than one server value.
        let additionalPreferredLanguages: [String]
        /// `subtitle_mode` from the cascade. `nil` → fall back to "auto".
        let mode: SubtitleMode?
        /// Whether forced subs should be auto-selected when available.
        let showForced: Bool
        /// Apple's Forced Only display mode.
        let forcedOnly: Bool
        /// Prefer CC/SDH over plain subtitles when Apple requests the
        /// accessibility media characteristics.
        let preferAccessibilityTracks: Bool
        /// An explicit device language stack is authoritative. If none of
        /// those languages exists, clear any server-selected subtitle rather
        /// than leaking the server profile back into device-settings mode.
        let disableWhenNoLanguageMatch: Bool
        /// Per-series sticky pick. Highest priority signal — if a track
        /// matches the signature, select it regardless of language /
        /// mode.
        let trackSignature: SubtitleTrackSignature?
        /// Tracks we can choose from (already-discovered embedded +
        /// sidecar entries).
        let availableSubtitles: [PlayerTrack]
        /// Language of the audio track currently playing. Used by
        /// "auto" mode to skip subs when audio matches the user's
        /// preferred subtitle language (e.g. English audio + English
        /// sub preference → no subs), and by "off" to find the forced
        /// track in that language.
        let currentAudioLanguage: String?
        /// The file's container (`FileVersion.container`). Decides which
        /// embedded bitmap tracks this player renders without a burn-in; nil
        /// assumes MKV.
        let sourceContainer: String?

        init(
            preferredLanguage: String?,
            fallbackLanguage: String? = nil,
            additionalPreferredLanguages: [String] = [],
            mode: SubtitleMode?,
            showForced: Bool,
            forcedOnly: Bool = false,
            preferAccessibilityTracks: Bool = false,
            disableWhenNoLanguageMatch: Bool = false,
            trackSignature: SubtitleTrackSignature?,
            availableSubtitles: [PlayerTrack],
            currentAudioLanguage: String?,
            sourceContainer: String? = nil
        ) {
            self.preferredLanguage = preferredLanguage
            self.fallbackLanguage = fallbackLanguage
            self.additionalPreferredLanguages = additionalPreferredLanguages
            self.mode = mode
            self.showForced = showForced
            self.forcedOnly = forcedOnly
            self.preferAccessibilityTracks = preferAccessibilityTracks
            self.disableWhenNoLanguageMatch = disableWhenNoLanguageMatch
            self.trackSignature = trackSignature
            self.availableSubtitles = availableSubtitles
            self.currentAudioLanguage = currentAudioLanguage
            self.sourceContainer = sourceContainer
        }

        func with(availableSubtitles: [PlayerTrack]) -> Inputs {
            Inputs(
                preferredLanguage: preferredLanguage,
                fallbackLanguage: fallbackLanguage,
                additionalPreferredLanguages: additionalPreferredLanguages,
                mode: mode,
                showForced: showForced,
                forcedOnly: forcedOnly,
                preferAccessibilityTracks: preferAccessibilityTracks,
                disableWhenNoLanguageMatch: disableWhenNoLanguageMatch,
                trackSignature: trackSignature,
                availableSubtitles: availableSubtitles,
                currentAudioLanguage: currentAudioLanguage,
                sourceContainer: sourceContainer
            )
        }
    }

    /// Resolve a subtitle pick. Caller is expected to skip this when
    /// the user already chose something explicit (e.g. via the route
    /// arguments) — the resolver is for the "no override" case.
    static func resolve(_ inputs: Inputs) -> SubtitleAutoSelection {
        // A track the server refuses to deliver is never an automatic pick.
        let inputs = inputs.availableSubtitles.contains(where: \.hasUnsupportedFormat)
            ? inputs.with(availableSubtitles: inputs.availableSubtitles.filter { !$0.hasUnsupportedFormat })
            : inputs
        if inputs.availableSubtitles.isEmpty {
            return inputs.disableWhenNoLanguageMatch ? .disable : .noChange
        }

        let mode = inputs.mode ?? .auto

        if mode == .off {
            // Off turns dialogue subtitles off, not forced ones: with "show
            // forced subtitles" on, the forced track in the language of the
            // audio that will play still covers foreign-language lines, as
            // the settings copy promises and as web does (Android follows in
            // silo-android#572).
            //
            // Reached by every automatic start: the start request's intent
            // (`initialProtocolV3SubtitleIntent`) when the load carries no
            // subtitle index, which covers detail-page Play with the server
            // mode Off, next episode, Up Next and on-deck starts; the
            // post-load pass (`applyAutoSubtitlePreferencesIfNeeded`) until
            // the viewer picks a track; and the detail page's Auto preview.
            // Not reached for an Off the viewer chose: an Off tap in the
            // player sets the playback's explicit choice and carries `-1`
            // into its reloads, and an Off picked in the detail page's
            // selector on this visit launches with `-1`, also after the
            // viewer returns from the player.
            return forcedInAudioLanguage(inputs)
        }

        let preferredLanguages = orderedLanguages(from: inputs)

        if inputs.forcedOnly {
            if let forced = bestLanguageMatch(
                preferredLanguages,
                in: inputs.availableSubtitles.filter(\.isForced),
                preferForced: true,
                preferAccessibility: inputs.preferAccessibilityTracks,
                sourceContainer: inputs.sourceContainer
            ) {
                return .select(forced)
            }
            return .disable
        }

        if let signature = inputs.trackSignature,
           let match = savedTrack(signature, in: inputs.availableSubtitles) {
            // Only the saved track itself keeps signs alone over the fallback,
            // not a forced track that merely shares its language.
            if match.isForced,
               let full = fullFallback(over: orderedLanguages(from: inputs), inputs, mode: mode) {
                let saved = isSavedTrack(match, signature)
                    ? match : inputs.availableSubtitles.first { isSavedTrack($0, signature) }
                return .select(saved ?? full)
            }
            return .select(match)
        }

        guard !preferredLanguages.isEmpty else {
            // There is no language to choose by, so no dialogue subtitles in
            // any mode: not `.noChange`, which would start the file's default
            // track.
            return forcedInAudioLanguage(inputs)
        }

        // Auto mode skips subs when the audio is already in the
        // preferred subtitle language — the one case where the forced
        // (signs/foreign-dialogue-only) track is what "show forced
        // subtitles" is FOR. Mirrors the Android resolver.
        if mode == .auto, let audio = inputs.currentAudioLanguage,
           preferredLanguages.contains(where: { languagesMatch(audio, $0) }) {
            if inputs.showForced,
               let matchingLanguage = preferredLanguages.first(where: {
                   normalizedLanguageIdentifier(audio) == normalizedLanguageIdentifier($0)
               }) ?? preferredLanguages.first(where: { languagesMatch(audio, $0) }),
               let forced = bestLanguageMatch(
                   matchingLanguage,
                   in: inputs.availableSubtitles.filter(\.isForced),
                   preferForced: true,
                   preferAccessibility: inputs.preferAccessibilityTracks,
                   sourceContainer: inputs.sourceContainer
               ) {
                return .select(forced)
            }
            return .disable
        }

        // The user wants readable subs in this language: always the
        // full-dialogue track. `showForced` must NOT steal this pick —
        // a forced track is signs-only and reads as "subtitles stopped
        // working" minutes into any dialogue scene.
        if let pick = bestLanguageMatch(
            preferredLanguages,
            in: inputs.availableSubtitles,
            preferForced: false,
            preferAccessibility: inputs.preferAccessibilityTracks,
            sourceContainer: inputs.sourceContainer
        ) {
            return .select(fullFallback(over: preferredLanguages, inputs, mode: mode) ?? pick)
        }

        // Nothing in the preferred language: the viewer's fallback language.
        // In Auto, audio they already understand needs no full subtitles, so
        // the file's default track must not start either.
        if let fallback = usableFallbackLanguage(inputs.fallbackLanguage, preferred: inputs.preferredLanguage) {
            if mode == .auto, let audio = inputs.currentAudioLanguage, languagesMatch(audio, fallback) {
                guard inputs.showForced,
                      let forced = bestLanguageMatch(
                          audio,
                          in: inputs.availableSubtitles.filter(\.isForced),
                          preferForced: true,
                          preferAccessibility: inputs.preferAccessibilityTracks,
                          sourceContainer: inputs.sourceContainer
                      ) else {
                    return .disable
                }
                return .select(forced)
            }
            if let pick = bestFallbackMatch(fallback, in: inputs.availableSubtitles, inputs) {
                return .select(pick)
            }
        }

        // No matching language. `always` could fall back to anything,
        // but unless forced subs are wanted we'd rather show nothing
        // than a random language the user can't read.
        if !inputs.disableWhenNoLanguageMatch,
           inputs.showForced,
           let forced = inputs.availableSubtitles.first(where: { $0.isForced }) {
            return .select(forced)
        }
        return inputs.disableWhenNoLanguageMatch ? .disable : .noChange
    }

    /// The forced track in the language of the audio that plays, when forced
    /// subtitles are wanted, else off. Audio in no known language matches none.
    private static func forcedInAudioLanguage(_ inputs: Inputs) -> SubtitleAutoSelection {
        guard inputs.showForced,
              let audio = TrackSelectionPersistence.taggedLanguage(inputs.currentAudioLanguage),
              let forced = bestLanguageMatch(
                  audio,
                  in: inputs.availableSubtitles.filter(\.isForced),
                  preferForced: true,
                  preferAccessibility: inputs.preferAccessibilityTracks,
                  sourceContainer: inputs.sourceContainer
              ) else {
            return .disable
        }
        return .select(forced)
    }

    /// Whether a subtitle the viewer picked for this title (the server's
    /// `effective_subtitle_track_signature`, which only a saved pick sets)
    /// can play on a file with `tracks`. A saved pick outranks the device's
    /// caption policy, so with Use Device Settings on this decides which of
    /// the two chooses the subtitle. A pick in a language the file doesn't
    /// offer leaves the choice to the device: a title such as "SUBRIP" names
    /// the codec, not the track, so it can't stand in for the language.
    static func savedPickApplies(
        _ signature: SubtitleTrackSignature?,
        to tracks: [SubtitleTrack]
    ) -> Bool {
        savedPickApplies(signature, toPlayerTracks: SubtitleTrackCandidates.playerTracks(from: tracks))
    }

    /// Whether a saved pick describes a track at all: by its language, its
    /// title or its format. For a file whose subtitle list isn't known yet.
    static func savedPickNamesATrack(_ signature: SubtitleTrackSignature?) -> Bool {
        guard let signature else { return false }
        return [signature.language, signature.label, signature.codec].contains { !($0 ?? "").isEmpty }
    }

    /// `savedPickApplies` against player tracks: a download's list is known
    /// only once it is probed.
    static func savedPickApplies(_ signature: SubtitleTrackSignature?, toPlayerTracks tracks: [PlayerTrack]) -> Bool {
        guard let signature else { return false }
        // `resolve` never picks an unsupported track, so it can't carry the pick.
        let tracks = tracks.filter { !$0.hasUnsupportedFormat }
        if isUnnamed(signature) { return unnamedMatch(signature, in: tracks) != nil }
        if let language = TrackSelectionPersistence.taggedLanguage(signature.language) {
            return tracks.contains { track in
                guard let trackLanguage = track.lang, !trackLanguage.isEmpty else { return false }
                return languagesMatch(trackLanguage, language)
            }
        }
        guard let label = signature.label, !label.isEmpty else { return false }
        return tracks.contains {
            TrackSelectionPersistence.taggedLanguage($0.lang) == nil
                && $0.title?.localizedCaseInsensitiveContains(label) == true
        }
    }

    // MARK: - Matching helpers

    /// The track a saved pick stands for among `tracks`, for the player and
    /// for the title page.
    static func savedTrack(_ signature: SubtitleTrackSignature, in tracks: [PlayerTrack]) -> PlayerTrack? {
        isUnnamed(signature) ? unnamedMatch(signature, in: tracks) : bestSignatureMatch(signature, in: tracks)
    }

    /// Score-based signature match. Higher score = better. Returns the
    /// top scorer, or nil when no track matched a strong signal
    /// (language or label) — forced/HI/codec equality alone is
    /// meaningless since `false == false` holds for nearly every track,
    /// and a weak "match" would hijack the Auto path.
    private static func bestSignatureMatch(
        _ sig: SubtitleTrackSignature,
        in tracks: [PlayerTrack]
    ) -> PlayerTrack? {
        // A commentary transcribes the commentary, not the film, so the
        // remembered track's role outranks every trait it shares with another.
        let sigCommentary = titleIndicatesCommentary(sig.label)
        let sigLang = TrackSelectionPersistence.taggedLanguage(sig.language)
        var best: (track: PlayerTrack, rank: (Int, Int, Int))?
        for track in tracks {
            // A track in another known language, or in one when the remembered
            // track had none, can't be it, whatever its title or flags share.
            let trackLang = TrackSelectionPersistence.taggedLanguage(track.lang)
            if let trackLang, sigLang.map({ !languagesMatch(trackLang, $0) }) ?? true {
                continue
            }
            var score = 0
            var strongSignal = false
            if let sigLang, let trackLang, languagesMatch(trackLang, sigLang) {
                score += 5
                strongSignal = true
            }
            if sig.forced == track.isForced {
                score += 1
            }
            if sig.hearingImpaired == track.isHearingImpaired {
                score += 1
            }
            if sig.codec != nil, normalizedCodec(sig.codec) == normalizedCodec(track.codec) {
                score += 1
            }
            if let sigLabel = sig.label, !sigLabel.isEmpty,
               let title = track.title,
               title.localizedCaseInsensitiveContains(sigLabel) {
                score += 2
                strongSignal = true
            }
            let rank = (titleIndicatesCommentary(track.title) == sigCommentary ? 1 : 0, score,
                        sig.source != nil && sharesSource(sig, track) ? 1 : 0)
            if strongSignal, best.map({ rank > $0.rank }) ?? true {
                best = (track, rank)
            }
        }
        return best?.track
    }

    /// Whether `track` is the one `signature` was saved from, by the
    /// members web's `subtitleTrackMatchesSignature` compares; an empty label
    /// matches any. A pick can be saved while streaming and read for a
    /// download, or the other way around, so what a download changes doesn't
    /// count: names that only restate the codec, language or flags, the source (a prepared
    /// MP4 has its ASS and PGS tracks as sidecars), and in a prepared MP4 the
    /// missing title and the `mov_text` that plain text becomes.
    static func isSavedTrack(_ track: PlayerTrack, _ signature: SubtitleTrackSignature) -> Bool {
        let saved = PlayerTrack(
            trackId: 0, kind: .sub, title: signature.label, lang: signature.language, codec: signature.codec,
            audioChannelCount: nil, bitrate: nil, isDefault: false, isForced: signature.forced,
            isHearingImpaired: signature.hearingImpaired, isExternal: false, isSelected: false, ffIndex: nil, srcId: nil
        )
        func codec(_ track: PlayerTrack) -> String {
            switch ApplePlaybackV3Capabilities.normalizedSubtitleCodec(PlayerTrack.normalizedText(track.codec) ?? "") {
            // The formats the server delivers PGS and SSA tracks in.
            case "sup": "hdmv_pgs_subtitle"
            case "ssa": "ass"
            case let other: other
            }
        }
        // An untitled track goes by its language, as a code from the server or
        // a name from the engine, and a sidecar can go by its file name.
        func title(_ track: PlayerTrack) -> String? {
            guard let title = track.meaningfulTitle else { return nil }
            let fileExtension = (title as NSString).pathExtension.lowercased()
            if ["srt", "ass", "ssa", "vtt", "sup", "sub"].contains(fileExtension) { return nil }
            if namesOnlyFormat(title, codec: track.codec, external: signature.source == "external") { return nil }
            guard let language = track.normalizedLanguageCode else { return title }
            return languagesMatch(title, language)
                || title == Locale.current.localizedString(forIdentifier: language) ? nil : title
        }
        let codecs: Set = [codec(saved), codec(track)]
        let converted = codecs.contains("mov_text")
        guard saved.isForced == track.isForced, saved.isHearingImpaired == track.isHearingImpaired,
              sameLanguageAndRegion(saved.normalizedLanguageCode, track.normalizedLanguageCode),
              codecs.count == 1 || (converted && codecs.isSubset(of: ["mov_text", "subrip", "webvtt"]))
        else { return false }
        guard saved.normalizedTitle != nil else { return true }
        guard let savedTitle = title(saved), let trackTitle = title(track) else {
            return converted || (title(saved) == nil && title(track) == nil)
        }
        return savedTitle.caseInsensitiveCompare(trackTitle) == .orderedSame
    }

    /// The same language, and the same region or script when both name one.
    private static func sameLanguageAndRegion(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        let tags = [a, b].map(PlaybackLanguageOption.languageIdentity)
        return tags[0] == tags[1] || (languagesMatch(a, b) && !tags.allSatisfy { $0.contains("-") })
    }

    /// Whether nothing but its format describes the remembered track. Another
    /// track can share that, whatever its language.
    private static func isUnnamed(_ signature: SubtitleTrackSignature) -> Bool {
        TrackSelectionPersistence.taggedLanguage(signature.language) == nil
            && namesOnlyFormat(signature.label, codec: signature.codec, external: signature.source == "external")
    }

    /// Whether a title is missing or made up from the codec: the server calls
    /// an untitled track "SUBRIP", the engine "Track 2 (srt)" or "UND (srt)",
    /// or "External 1" for a sidecar.
    static func namesOnlyFormat(_ title: String?, codec: String?, external: Bool) -> Bool {
        guard let title = PlayerTrack.normalizedText(title) else { return true }
        if external, title.wholeMatch(of: #/External \d+/#) != nil { return true }
        let format = title.wholeMatch(of: #/(?:Track \d+|UND) \((.+)\)/#).map { String($0.1) } ?? title
        return normalizedCodec(format) == normalizedCodec(codec)
    }

    /// SSA counts as ASS, which a prepared download turns it into.
    private static func normalizedCodec(_ codec: String?) -> String {
        let codec = ApplePlaybackV3Capabilities.normalizedSubtitleCodec(codec ?? "")
        return codec == "ssa" ? "ass" : codec
    }

    /// This app saves a downloaded subtitle as external, others as downloaded.
    private static func sharesSource(_ sig: SubtitleTrackSignature, _ track: PlayerTrack) -> Bool {
        let source = sig.source ?? "embedded"
        return source == "downloaded" ? track.isDownloaded : track.isExternal == (source == "external")
    }

    /// The remembered track when `isUnnamed`: an untagged one sharing every
    /// other trait, by the same made-up title first, then any untitled one. As
    /// on web, a pick saved with no title at all also accepts a titled track,
    /// though not a commentary.
    private static func unnamedMatch(_ sig: SubtitleTrackSignature, in tracks: [PlayerTrack]) -> PlayerTrack? {
        let codec = normalizedCodec(sig.codec)
        guard !codec.isEmpty else { return nil }
        let matches = tracks.filter {
            TrackSelectionPersistence.taggedLanguage($0.lang) == nil && !titleIndicatesCommentary($0.title)
                && normalizedCodec($0.codec) == codec && sharesSource(sig, $0)
                && sig.forced == $0.isForced && sig.hearingImpaired == $0.isHearingImpaired
        }
        let label = PlayerTrack.normalizedText(sig.label)
        return matches.first { PlayerTrack.normalizedText($0.title) == label }
            ?? matches.first { namesOnlyFormat($0.title, codec: $0.codec, external: $0.isExternal) }
            ?? (label == nil ? matches.first : nil)
    }

    /// Pick the best language-matched track. Prefers non-forced
    /// (full-dialogue) when `preferForced` is false; otherwise the
    /// first forced match if any. Falls back to the first language
    /// match in either category.
    private static func bestLanguageMatch(
        _ language: String,
        in tracks: [PlayerTrack],
        preferForced: Bool,
        preferAccessibility: Bool = false,
        sourceContainer: String?
    ) -> PlayerTrack? {
        bestLanguageMatch(
            [language],
            in: tracks,
            preferForced: preferForced,
            preferAccessibility: preferAccessibility,
            sourceContainer: sourceContainer
        )
    }

    /// Apply track-class priority before regional exactness: a full-dialogue
    /// generic-language track must beat an exact signs-only track. Within the
    /// same class, exhaust Apple's ordered exact locale matches before falling
    /// back to primary-language equivalence.
    private static func bestLanguageMatch(
        _ languages: [String],
        in tracks: [PlayerTrack],
        preferForced: Bool,
        preferAccessibility: Bool,
        sourceContainer: String?
    ) -> PlayerTrack? {
        let predicates = rankedTrackClassPredicates(
            preferForced: preferForced,
            preferAccessibility: preferAccessibility,
            sourceContainer: sourceContainer
        )
        for predicate in predicates {
            for language in languages {
                let normalized = normalizedLanguageIdentifier(language)
                if let exact = preferredSource(in: tracks.filter { track in
                    predicate(track)
                        && track.lang.map(normalizedLanguageIdentifier) == normalized
                }) {
                    return exact
                }
            }
            for language in languages {
                if let fallback = preferredSource(in: tracks.filter { track in
                    predicate(track)
                        && track.lang.map { languagesMatch($0, language) } == true
                }) {
                    return fallback
                }
            }
        }
        return nil
    }

    /// Ranking within the matching tracks, each tier only breaking ties in
    /// the one before (silo-server #1849's web and Jellyfin rule):
    /// 1. any other track beats a commentary track, which transcribes a
    ///    commentary rather than the film;
    /// 2. a track this player renders itself beats one needing a burn-in;
    /// 3. the track class: full dialogue beats forced, plain beats SDH;
    /// 4. embedded beats external beats downloaded (`preferredSource`).
    /// A commentary or burn-in track still wins when nothing else matches.
    private static func rankedTrackClassPredicates(
        preferForced: Bool,
        preferAccessibility: Bool,
        sourceContainer: String?
    ) -> [(PlayerTrack) -> Bool] {
        let classes = trackClassPredicates(
            preferForced: preferForced,
            preferAccessibility: preferAccessibility
        )
        return [false, true].flatMap { commentary in
            [false, true].flatMap { burnIn in
                classes.map { matchesClass in
                    {
                        titleIndicatesCommentary($0.title) == commentary
                            && needsBurnIn($0, sourceContainer: sourceContainer) == burnIn
                            && matchesClass($0)
                    }
                }
            }
        }
    }

    /// Embedded first: a muxed track was timed against this release, while a
    /// sidecar may have been cut for another one. `min(by:)` keeps the first
    /// of equal elements, so a full tie stays in list order.
    private static func preferredSource(in tracks: [PlayerTrack]) -> PlayerTrack? {
        tracks.min { sourceRank($0) < sourceRank($1) }
    }

    private static func sourceRank(_ track: PlayerTrack) -> Int {
        if !track.isExternal { return 0 }
        return track.isDownloaded ? 2 : 1
    }

    /// Whether showing the track needs a server burn-in on this player. The
    /// original-file route declares no bitmap sidecars, and renders an embedded
    /// bitmap track only when the container's native capability lists its
    /// codec (`ApplePlaybackV3Capabilities`): PGS/DVD/DVB in MKV, PGS only in
    /// MPEG-TS and M2TS, none in MP4. So a bitmap sidecar or download
    /// qualifies, as does other embedded bitmap or XSUB. A nil container assumes MKV. The
    /// inventory's `burn_in_only` is not used: it also marks embedded DVD/DVB,
    /// which play here without one.
    ///
    /// The server may still choose a packaged delivery, which burns in any
    /// bitmap track, but it decides that after this resolver runs for the
    /// start request; ranking against the original-file route keeps the
    /// detail preview, the start request and the post-load pass in agreement.
    static func needsBurnIn(_ track: PlayerTrack, sourceContainer: String? = nil) -> Bool {
        guard let codec = track.codec, SubtitleCodecClassifier.isBitmap(codec) else { return false }
        if track.isExternal { return true }
        let nativeCodecs = ApplePlaybackV3Capabilities.nativeEmbeddedSubtitleCapabilities(
            containers: [sourceContainer ?? "mkv"]
        ).flatMap(\.codecs)
        return !nativeCodecs.contains(ApplePlaybackV3Capabilities.normalizedSubtitleCodec(codec))
    }

    private static func trackClassPredicates(
        preferForced: Bool,
        preferAccessibility: Bool
    ) -> [(PlayerTrack) -> Bool] {
        let accessible: (PlayerTrack) -> Bool = {
            !$0.isForced && ($0.isHearingImpaired || titleIndicatesHearingImpaired($0.title))
        }
        let plain: (PlayerTrack) -> Bool = {
            !$0.isForced && !$0.isHearingImpaired && !titleIndicatesHearingImpaired($0.title)
        }
        let nonForced: (PlayerTrack) -> Bool = { !$0.isForced }
        let forced: (PlayerTrack) -> Bool = { $0.isForced }

        if preferForced { return [forced, accessible, plain, nonForced, { _ in true }] }
        if preferAccessibility { return [accessible, plain, nonForced, forced, { _ in true }] }
        return [plain, nonForced, forced, { _ in true }]
    }

    /// The full fallback-language track that replaces the preferred language's
    /// when all of those are forced: signs alone don't carry the dialogue.
    /// Nil in Auto when the audio is already in either language.
    private static func fullFallback(
        over preferredLanguages: [String],
        _ inputs: Inputs,
        mode: SubtitleMode
    ) -> PlayerTrack? {
        guard let fallback = usableFallbackLanguage(inputs.fallbackLanguage, preferred: inputs.preferredLanguage) else { return nil }
        if mode == .auto, let audio = inputs.currentAudioLanguage,
           (preferredLanguages + [fallback]).contains(where: { languagesMatch(audio, $0) }) { return nil }
        let full = inputs.availableSubtitles.filter { !$0.isForced }
        guard !full.contains(where: { track in
            track.lang.map { lang in preferredLanguages.contains { languagesMatch(lang, $0) } } == true
        }) else { return nil }
        return bestFallbackMatch(fallback, in: full, inputs)
    }

    /// The best track in the fallback language. A viewer who picked SDH gets it
    /// here too, first from the pick's own source, as on web and Android.
    /// Downloads come last: they are unknown until playback starts, so choosing
    /// one would replace the track that already plays.
    private static func bestFallbackMatch(
        _ fallback: String,
        in tracks: [PlayerTrack],
        _ inputs: Inputs
    ) -> PlayerTrack? {
        func best(in tracks: [PlayerTrack], preferAccessibility: Bool) -> PlayerTrack? {
            bestLanguageMatch(
                fallback,
                in: tracks,
                preferForced: false,
                preferAccessibility: preferAccessibility,
                sourceContainer: inputs.sourceContainer
            )
        }
        let signature = inputs.trackSignature
        let pickedAccessible = signature.map {
            $0.hearingImpaired || titleIndicatesHearingImpaired($0.label)
        } ?? false
        if let signature, pickedAccessible {
            let usable = tracks.filter {
                !$0.isForced && !titleIndicatesCommentary($0.title)
                    && !needsBurnIn($0, sourceContainer: inputs.sourceContainer)
            }
            let known = usable.filter { !$0.isDownloaded }
            for candidates in [known.filter { sharesSource(signature, $0) }, known, usable] {
                if let match = best(in: candidates, preferAccessibility: true) { return match }
            }
        }
        return best(in: tracks, preferAccessibility: inputs.preferAccessibilityTracks || pickedAccessible)
    }

    /// The fallback language when it can change the pick: both languages name
    /// a real language, and not the same one.
    static func usableFallbackLanguage(_ fallback: String?, preferred: String?) -> String? {
        guard let preferred = concreteLanguage(preferred),
              let fallback = concreteLanguage(fallback),
              !languagesMatch(preferred, fallback) else { return nil }
        return fallback
    }

    static func concreteLanguage(_ language: String?) -> String? {
        guard let language = language?.trimmingCharacters(in: .whitespacesAndNewlines),
              !language.isEmpty, language.lowercased() != "und",
              !PlaybackPrefSentinel.isOriginalLanguage(language) else { return nil }
        return language
    }

    private static func orderedLanguages(from inputs: Inputs) -> [String] {
        guard let first = inputs.preferredLanguage, !first.isEmpty else { return [] }
        var result: [String] = []
        for language in [first] + inputs.additionalPreferredLanguages
            where TrackSelectionPersistence.taggedLanguage(language) != nil {
            let normalized = normalizedLanguageIdentifier(language)
            if !result.contains(where: {
                normalizedLanguageIdentifier($0) == normalized
            }) {
                result.append(language)
            }
        }
        return result
    }

    /// A commentary track: a word in the title that starts with "comment"
    /// (Commentary, Commentaire, Comments). The server's audio test
    /// (`mediatrack.IsCommentaryTrack`) matches "comment" anywhere, but a
    /// sidecar's title is often its file name, and the French "comment"
    /// ("how") starts many titles.
    private static func titleIndicatesCommentary(_ title: String?) -> Bool {
        guard let title else { return false }
        return title.lowercased().range(of: #"(^|[^a-z0-9])comment[a-z]"#, options: .regularExpression) != nil
    }

    /// CC/SDH detection from the track title, for files that label the
    /// track ("English (CC)", "English SDH") without setting the ffmpeg
    /// hearing-impaired disposition flag. "cc"/"sdh" must match as whole
    /// tokens — a bare substring check would hit words like "soccer".
    static func titleIndicatesHearingImpaired(_ title: String?) -> Bool {
        guard let title, !title.isEmpty else { return false }
        let lowered = title.lowercased()
        if lowered.contains("hearing impaired") || lowered.contains("closed caption") {
            return true
        }
        let tokens = lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return tokens.contains("cc") || tokens.contains("sdh")
    }

    /// Loose ISO 639 comparison. Foundation canonicalizes arbitrary alpha-2,
    /// alpha-3 terminology, and alpha-3 bibliographic spellings before the
    /// primary language subtags are compared. This keeps Apple locale tags
    /// such as `nl-NL` equivalent to mux metadata such as `nld` without a
    /// hand-maintained language allowlist.
    static func languagesMatch(_ a: String, _ b: String) -> Bool {
        let la = normalizedLanguageIdentifier(a)
        let lb = normalizedLanguageIdentifier(b)
        if la == lb { return true }
        return canonicalPrimaryLanguage(la) == canonicalPrimaryLanguage(lb)
    }

    private static func normalizedLanguageIdentifier(_ identifier: String) -> String {
        identifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
    }

    private static func canonicalPrimaryLanguage(_ identifier: String) -> String {
        let primary = identifier.split(separator: "-").first.map(String.init) ?? identifier
        let languageCode = Locale(identifier: primary).language.languageCode
        return languageCode?.identifier(.alpha2)
            ?? languageCode?.identifier(.alpha3)
            ?? primary
    }
}
