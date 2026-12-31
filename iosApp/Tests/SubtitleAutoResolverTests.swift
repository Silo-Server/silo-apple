import XCTest
@testable import Silo

final class SubtitleAutoResolverTests: XCTestCase {
    private func track(
        id: Int64,
        lang: String?,
        forced: Bool = false,
        hearingImpaired: Bool = false,
        title: String? = nil,
        codec: String = "subrip",
        external: Bool = false,
        downloaded: Bool = false,
        unsupported: Bool = false
    ) -> PlayerTrack {
        var result = PlayerTrack(
            trackId: id,
            kind: .sub,
            title: title,
            lang: lang,
            codec: codec,
            audioChannelCount: nil,
            bitrate: nil,
            isDefault: false,
            isForced: forced,
            isHearingImpaired: hearingImpaired,
            isExternal: external || downloaded,
            isSelected: false,
            ffIndex: external || downloaded ? nil : Int(id),
            srcId: external || downloaded ? Int(id) : nil,
            isDownloaded: downloaded
        )
        result.hasUnsupportedFormat = unsupported
        return result
    }

    private func inputs(
        preferredLanguage: String?,
        mode: SubtitleMode?,
        showForced: Bool,
        tracks: [PlayerTrack],
        audioLanguage: String?,
        additionalLanguages: [String] = [],
        forcedOnly: Bool = false,
        preferAccessibility: Bool = false,
        disableWhenNoLanguageMatch: Bool = false,
        signature: SubtitleTrackSignature? = nil,
        sourceContainer: String? = nil
    ) -> SubtitleAutoResolver.Inputs {
        SubtitleAutoResolver.Inputs(
            preferredLanguage: preferredLanguage,
            additionalPreferredLanguages: additionalLanguages,
            mode: mode,
            showForced: showForced,
            forcedOnly: forcedOnly,
            preferAccessibilityTracks: preferAccessibility,
            disableWhenNoLanguageMatch: disableWhenNoLanguageMatch,
            trackSignature: signature,
            availableSubtitles: tracks,
            currentAudioLanguage: audioLanguage,
            sourceContainer: sourceContainer
        )
    }

    /// Auto mode with audio already in the preferred language: full subs
    /// are redundant, and THIS is the case "show forced" exists for —
    /// select the forced track instead of disabling (Android parity).
    func testAudioLanguageMatchSelectsForcedWhenWanted() {
        let forced = track(id: 13, lang: "eng", forced: true)
        let full = track(id: 14, lang: "eng")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "en",
            mode: .auto,
            showForced: true,
            tracks: [forced, full],
            audioLanguage: "eng"
        ))
        XCTAssertEqual(result, .select(forced))
    }

    /// Tracks labelled CC/SDH in the title but missing the ffmpeg
    /// hearing-impaired disposition flag are still demoted below a plain
    /// track in the same language.
    func testFullPickDemotesTitleOnlyCCTracks() {
        let cc = track(id: 12, lang: "eng", title: "English (CC)")
        let sdh = track(id: 13, lang: "eng", title: "English SDH")
        let full = track(id: 14, lang: "eng", title: "English")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "en",
            mode: .auto,
            showForced: false,
            tracks: [cc, sdh, full],
            audioLanguage: "kor"
        ))
        XCTAssertEqual(result, .select(full))
    }

    /// The CC token check must not misread ordinary words containing
    /// "cc" — a title like "Soccer Cut" is a normal dialogue track.
    func testCCTokenDoesNotMatchInsideWords() {
        XCTAssertFalse(SubtitleAutoResolver.titleIndicatesHearingImpaired("Soccer Cut"))
        XCTAssertTrue(SubtitleAutoResolver.titleIndicatesHearingImpaired("English (CC)"))
        XCTAssertTrue(SubtitleAutoResolver.titleIndicatesHearingImpaired("English [SDH]"))
        XCTAssertTrue(SubtitleAutoResolver.titleIndicatesHearingImpaired("Closed Captions"))
        XCTAssertFalse(SubtitleAutoResolver.titleIndicatesHearingImpaired(nil))
    }

    func testSystemLanguageStackFallsBackInOrder() {
        let french = track(id: 10, lang: "fra")
        let spanish = track(id: 11, lang: "spa")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "de-DE",
            mode: .always,
            showForced: false,
            tracks: [spanish, french],
            audioLanguage: "eng",
            additionalLanguages: ["es-ES", "fr-FR"]
        ))
        XCTAssertEqual(result, .select(spanish))
    }

    func testExactRegionalLanguageWinsBeforePrimarySubtagFallback() {
        let brazilianPortuguese = track(id: 10, lang: "pt-BR")
        let portugalPortuguese = track(id: 11, lang: "pt-PT")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "pt-PT",
            mode: .always,
            showForced: false,
            tracks: [brazilianPortuguese, portugalPortuguese],
            audioLanguage: "eng"
        ))
        XCTAssertEqual(result, .select(portugalPortuguese))
    }

    func testFullDialogueTrackBeatsExactRegionalForcedTrack() {
        let exactForced = track(id: 10, lang: "pt-PT", forced: true)
        let genericFull = track(id: 11, lang: "pt")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "pt-PT",
            mode: .always,
            showForced: true,
            tracks: [exactForced, genericFull],
            audioLanguage: "eng"
        ))
        XCTAssertEqual(result, .select(genericFull))
    }

    func testRegionalLanguageStackExhaustsExactMatchesBeforeFallback() {
        let arbitraryFallback = track(id: 10, lang: "pt-AO")
        let exactSecondPreference = track(id: 11, lang: "pt-PT")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "pt-BR",
            mode: .always,
            showForced: false,
            tracks: [arbitraryFallback, exactSecondPreference],
            audioLanguage: "eng",
            additionalLanguages: ["pt-PT"]
        ))
        XCTAssertEqual(result, .select(exactSecondPreference))
    }

    func testSystemLanguageMatchesArbitraryISOThreeLetterMetadata() {
        let dutch = track(id: 10, lang: "nld")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "nl-NL",
            mode: .always,
            showForced: false,
            tracks: [dutch],
            audioLanguage: "eng"
        ))
        XCTAssertEqual(result, .select(dutch))
        XCTAssertTrue(SubtitleAutoResolver.languagesMatch("dut", "nl-NL"))
    }

    func testSystemAccessibilityCharacteristicPrefersSDH() {
        let plain = track(id: 10, lang: "eng", title: "English")
        let sdh = track(id: 11, lang: "eng", hearingImpaired: true, title: "English SDH")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "en",
            mode: .always,
            showForced: false,
            tracks: [plain, sdh],
            audioLanguage: "eng",
            preferAccessibility: true
        ))
        XCTAssertEqual(result, .select(sdh))
    }

    func testSystemForcedOnlyNeverSelectsFullDialogueTrack() {
        let full = track(id: 10, lang: "eng")
        let forcedSpanish = track(id: 11, lang: "spa", forced: true)
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "en",
            mode: .auto,
            showForced: true,
            tracks: [full, forcedSpanish],
            audioLanguage: "eng",
            additionalLanguages: ["es"],
            forcedOnly: true
        ))
        XCTAssertEqual(result, .select(forcedSpanish))
    }

    func testSystemForcedOnlyDisablesWhenNoForcedTrackExists() {
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "en",
            mode: .auto,
            showForced: true,
            tracks: [track(id: 10, lang: "eng")],
            audioLanguage: "eng",
            forcedOnly: true
        ))
        XCTAssertEqual(result, .disable)
    }

    func testSystemPolicyDisablesWhenNoSubtitleTracksAreAvailable() {
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "en",
            mode: .always,
            showForced: false,
            tracks: [],
            audioLanguage: "eng",
            disableWhenNoLanguageMatch: true
        ))
        XCTAssertEqual(result, .disable)
    }

    func testSystemForcedOnlyDoesNotSelectUnrequestedLanguage() {
        let frenchForced = track(id: 11, lang: "fra", forced: true)
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "en",
            mode: .auto,
            showForced: true,
            tracks: [frenchForced],
            audioLanguage: "eng",
            forcedOnly: true,
            disableWhenNoLanguageMatch: true
        ))
        XCTAssertEqual(result, .disable)
    }

    func testSystemLanguageMissClearsExistingServerSelection() {
        let english = track(id: 10, lang: "eng")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "es",
            mode: .always,
            showForced: false,
            tracks: [english],
            audioLanguage: "eng",
            disableWhenNoLanguageMatch: true
        ))
        XCTAssertEqual(result, .disable)
    }

    func testServerLanguageMissStillLeavesExistingSelectionAlone() {
        let english = track(id: 10, lang: "eng")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "es",
            mode: .always,
            showForced: false,
            tracks: [english],
            audioLanguage: "eng"
        ))
        XCTAssertEqual(result, .noChange)
    }

    // MARK: - Embedded, external, and downloaded tracks (silo-server #1849)

    private func englishPick(
        _ tracks: [PlayerTrack],
        showForced: Bool = false,
        sourceContainer: String? = nil
    ) -> SubtitleAutoSelection {
        SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "en",
            mode: .always,
            showForced: showForced,
            tracks: tracks,
            audioLanguage: "ja",
            sourceContainer: sourceContainer
        ))
    }

    /// The server refuses an embedded track whose format its probe didn't
    /// recognize, so automatic selection never picks one, even when it is
    /// the only track in the language or matches a saved pick.
    func testUnsupportedFormatTrackIsNeverPicked() {
        var unsupported = track(id: 3, lang: "eng", codec: "")
        unsupported.hasUnsupportedFormat = true
        let external = track(id: 0, lang: "eng", codec: "srt", external: true)
        XCTAssertEqual(englishPick([unsupported, external]), .select(external))
        XCTAssertEqual(englishPick([unsupported]), .noChange)
        let saved = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "en", mode: .always, showForced: false,
            tracks: [unsupported, external], audioLanguage: "ja",
            signature: SubtitleTrackSignature(source: "embedded", language: "eng")
        ))
        XCTAssertEqual(saved, .select(external))
    }

    func testExternalBeatsDownloaded() {
        let downloaded = track(id: 0, lang: "eng", codec: "srt", downloaded: true)
        let external = track(id: 1, lang: "eng", codec: "srt", external: true)
        XCTAssertEqual(englishPick([downloaded, external]), .select(external))
    }

    /// Track class outranks source: a file's own forced or SDH track never
    /// displaces the full external track the viewer asked for.
    func testEmbeddedForcedOrSDHDoesNotDisplaceFullExternal() {
        let external = track(id: 0, lang: "eng", codec: "srt", external: true)
        let forced = track(id: 3, lang: "eng", forced: true)
        let sdh = track(id: 4, lang: "eng", hearingImpaired: true)
        XCTAssertEqual(englishPick([external, forced, sdh], showForced: true), .select(external))
    }

    /// Original-file playback draws embedded PGS itself, so being a bitmap
    /// is no reason to lose to an external text file.
    func testEmbeddedPGSBeatsExternalText() {
        let external = track(id: 0, lang: "eng", codec: "srt", external: true)
        let pgs = track(id: 3, lang: "eng", codec: "hdmv_pgs_subtitle")
        XCTAssertFalse(SubtitleAutoResolver.needsBurnIn(pgs))
        XCTAssertEqual(englishPick([external, pgs]), .select(pgs))
    }

    /// A bitmap sidecar or download needs a server burn-in here, as does an
    /// embedded codec Aether has no decoder for.
    func testBurnInTracksLoseToRenderableTracks() {
        let externalPGS = track(id: 0, lang: "eng", codec: "pgs", external: true)
        let externalText = track(id: 1, lang: "eng", codec: "srt", external: true)
        let xsub = track(id: 3, lang: "eng", codec: "xsub")
        XCTAssertTrue(SubtitleAutoResolver.needsBurnIn(externalPGS))
        XCTAssertTrue(SubtitleAutoResolver.needsBurnIn(xsub))
        XCTAssertEqual(englishPick([externalPGS, xsub, externalText]), .select(externalText))
    }

    /// Native embedded bitmap rendering is per container: PGS plays from MKV
    /// and from a transport stream (TS, Blu-ray M2TS). Embedded PGS in MP4
    /// needs a burn-in, so a sidecar wins there.
    func testEmbeddedPGSLosesToExternalTextOnlyWhereItNeedsABurnIn() {
        let external = track(id: 0, lang: "eng", codec: "srt", external: true)
        let pgs = track(id: 3, lang: "eng", codec: "hdmv_pgs_subtitle")
        XCTAssertEqual(englishPick([external, pgs], sourceContainer: "mkv"), .select(pgs))
        XCTAssertEqual(englishPick([external, pgs], sourceContainer: "m2ts"), .select(pgs))
        XCTAssertEqual(englishPick([external, pgs], sourceContainer: "ts"), .select(pgs))
        XCTAssertEqual(englishPick([external, pgs], sourceContainer: "mp4"), .select(external))
    }

    /// A commentary subtitle transcribes the commentary, not the film, so the
    /// SDH track wins over it; it still wins as the only track in the language.
    func testCommentaryTrackLosesToSDHInTheSameLanguage() {
        let sdh = track(id: 4, lang: "eng", hearingImpaired: true, title: "SDH", codec: "hdmv_pgs_subtitle")
        let commentary = track(id: 20, lang: "eng", title: "Commentary with the director", codec: "hdmv_pgs_subtitle")
        let french = track(id: 24, lang: "fra", title: "Commentary", codec: "hdmv_pgs_subtitle")
        XCTAssertEqual(englishPick([sdh, commentary, french]), .select(sdh))
        XCTAssertEqual(englishPick([commentary, french]), .select(commentary))
    }

    /// The viewer picked the plain English track earlier; this episode has
    /// only SDH and a commentary. The commentary shares more traits with the
    /// plain pick, but transcribes something else.
    func testSeriesWatchedWithTheFilmsSubtitlesNeverMovesToACommentary() {
        let sdh = track(id: 4, lang: "eng", hearingImpaired: true, title: "SDH", codec: "hdmv_pgs_subtitle")
        let commentary = track(id: 20, lang: "eng", title: "Commentary with the director", codec: "hdmv_pgs_subtitle")
        func pick(_ label: String) -> SubtitleAutoSelection {
            SubtitleAutoResolver.resolve(inputs(
                preferredLanguage: "en", mode: .always, showForced: false,
                tracks: [sdh, commentary], audioLanguage: "ja",
                signature: SubtitleTrackSignature(
                    source: "embedded", language: "eng", codec: "hdmv_pgs_subtitle", label: label
                )
            ))
        }
        XCTAssertEqual(pick("English"), .select(sdh))
        XCTAssertEqual(pick("Director commentary"), .select(commentary))
    }

    /// A sidecar's title is often its file name, and the French "comment"
    /// ("how") starts many titles. Only the real commentary loses.
    func testFrenchWordCommentIsNotACommentary() {
        let sidecar = track(id: 0, lang: "fra", title: "Comment tuer son boss.fr", codec: "srt", external: true)
        let forced = track(id: 3, lang: "fra", forced: true, title: "Forced")
        let commentary = track(id: 4, lang: "fra", title: "Commentaire du réalisateur")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "fr", mode: .always, showForced: false,
            tracks: [sidecar, forced, commentary], audioLanguage: "ja"
        ))
        XCTAssertEqual(result, .select(sidecar))
    }

    func testBurnInTrackStillWinsWhenItIsTheOnlyMatch() {
        let externalPGS = track(id: 0, lang: "eng", codec: "pgs", external: true)
        let french = track(id: 3, lang: "fra")
        XCTAssertEqual(englishPick([externalPGS, french]), .select(externalPGS))
    }

    /// The remembered per-series track is not re-ranked: a signature that
    /// names an external track restores it over a same-language embedded one.
    func testSignatureNamingExternalTrackStillRestoresIt() {
        let external = track(id: 0, lang: "eng", title: "English (Director)", codec: "srt", external: true)
        let embedded = track(id: 3, lang: "eng", title: "English")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "en",
            mode: .always,
            showForced: false,
            tracks: [external, embedded],
            audioLanguage: "ja",
            signature: SubtitleTrackSignature(
                source: "external",
                language: "en",
                codec: "srt",
                label: "Director",
                forced: false,
                hearingImpaired: false
            )
        ))
        XCTAssertEqual(result, .select(external))
    }

    /// A remembered track's language outranks its title, codec, and flags: a
    /// Danish SDH pick titled like the codec doesn't land on an English SDH
    /// track with the same title when a Danish track exists.
    func testSignatureLanguageOutranksMatchingTitleAndFlags() {
        let englishSDH = track(id: 1, lang: "en", hearingImpaired: true, title: "SUBRIP")
        let danishForced = track(id: 2, lang: "da", forced: true, title: "Forced", codec: "ass")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "da",
            mode: .always,
            showForced: false,
            tracks: [englishSDH, danishForced],
            audioLanguage: "en",
            signature: SubtitleTrackSignature(
                source: "embedded",
                language: "da",
                codec: "subrip",
                label: "SUBRIP",
                forced: false,
                hearingImpaired: true
            )
        ))
        XCTAssertEqual(result, .select(danishForced))
    }

    /// A title shared by tracks in other languages (here the codec name)
    /// can't stand in for the remembered language.
    func testSignatureTitleDoesNotSelectATrackInAnotherLanguage() {
        let english = track(id: 1, lang: "en", title: "SUBRIP")
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "da",
            mode: .always,
            showForced: false,
            tracks: [english],
            audioLanguage: "ja",
            signature: SubtitleTrackSignature(
                source: "embedded",
                language: "da",
                codec: "subrip",
                label: "SUBRIP",
                forced: false,
                hearingImpaired: false
            )
        ))
        XCTAssertNotEqual(result, .select(english))
    }

    // MARK: - Mode off with forced subtitles

    func testModeOffWithShowForcedSelectsTheForcedTrackInTheAudioLanguage() {
        let tracks = [
            track(id: 1, lang: "en"),
            track(id: 2, lang: "fr", forced: true),
            track(id: 3, lang: "en", forced: true, title: "ENG FORCED"),
        ]
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "fr", mode: .off, showForced: true, tracks: tracks, audioLanguage: "eng"
        ))
        XCTAssertEqual(result, .select(tracks[2]))
    }

    /// Never a full-dialogue track, and never a forced track in another
    /// language than the audio.
    func testModeOffWithShowForcedDisablesWhenNoForcedTrackMatchesTheAudio() {
        let tracks = [track(id: 1, lang: "en"), track(id: 2, lang: "fr", forced: true)]
        XCTAssertEqual(
            SubtitleAutoResolver.resolve(inputs(
                preferredLanguage: "en", mode: .off, showForced: true, tracks: tracks, audioLanguage: "en"
            )),
            .disable
        )
        XCTAssertEqual(
            SubtitleAutoResolver.resolve(inputs(
                preferredLanguage: "en", mode: .off, showForced: true, tracks: tracks, audioLanguage: nil
            )),
            .disable,
            "an unknown audio language selects nothing"
        )
    }

    /// The per-series sticky pick does not bring dialogue subtitles back
    /// while the mode is off.
    func testModeOffIgnoresTheSeriesTrackSignature() {
        let tracks = [track(id: 1, lang: "en"), track(id: 2, lang: "en", forced: true)]
        let result = SubtitleAutoResolver.resolve(inputs(
            preferredLanguage: "en", mode: .off, showForced: true, tracks: tracks, audioLanguage: "en",
            signature: SubtitleTrackSignature(language: "en", forced: false, hearingImpaired: false)
        ))
        XCTAssertEqual(result, .select(tracks[1]))
    }

    /// A forced track picked while streaming is the same track in a download
    /// of the title, and the other way around, so it still beats the fallback.
    func testASavedForcedTrackIsRecognizedBetweenStreamingAndDownloads() {
        func check(
            _ language: String, _ codec: String, _ label: String?, external: Bool = false,
            and other: (language: String, codec: String, label: String?, external: Bool),
            same: Bool, line: UInt = #line
        ) {
            typealias Side = (language: String, codec: String, label: String?, external: Bool)
            let one: Side = (language, codec, label, external)
            for (saved, played) in [(one, other), (other, one)] {
                let tracks = [
                    track(id: 0, lang: played.language, forced: true, title: played.label, codec: played.codec,
                          external: played.external),
                    track(id: 1, lang: "en"),
                ]
                let result = SubtitleAutoResolver.resolve(.init(
                    preferredLanguage: language, fallbackLanguage: "en", mode: .always, showForced: false,
                    trackSignature: .init(source: saved.external ? "external" : "embedded", language: saved.language,
                                          codec: saved.codec, label: saved.label, forced: true),
                    availableSubtitles: tracks, currentAudioLanguage: "ko"
                ))
                XCTAssertEqual(result, .select(tracks[same ? 0 : 1]), line: line)
            }
        }
        // The server names an untitled track after its codec, the engine
        // after its language and codec.
        check("dut", "subrip", "SUBRIP", and: ("dut", "subrip", "DUT (subrip)", false), same: true)
        // A prepared MP4: plain text loses its title, ASS becomes a sidecar.
        check("dut", "subrip", "Signs", and: ("dut", "mov_text", "DUT (mov_text)", false), same: true)
        check("dut", "ass", "Signs", and: ("dut", "ass", "Signs", true), same: true)
        // A sidecar goes by its file name or, for some viewers, its language,
        // and the engine names an untitled one after its language.
        check("dut", "subrip", "dut", external: true, and: ("dut", "subrip", "Film.nl.forced.srt", true), same: true)
        check("pt-BR", "ass", "ASS",
              and: ("pt-BR", "ass", Locale.current.localizedString(forIdentifier: "pt-BR"), true), same: true)
        // PGS and SSA arrive under the names of their delivery formats.
        check("dut", "hdmv_pgs_subtitle", "Signs", and: ("dut", "sup", "Signs", true), same: true)
        check("dut", "ssa", "Signs", and: ("dut", "ass", "Signs", true), same: true)
        // The engine can drop the region, but another region is another track.
        check("pt-BR", "subrip", "SUBRIP", and: ("por", "subrip", "POR (subrip)", false), same: true)
        check("pt-BR", "subrip", "SUBRIP", and: ("pt-PT", "subrip", "SUBRIP", false), same: false)
        check("dut", "subrip", "Signs", and: ("dut", "subrip", "Songs", false), same: false)

        // The saved track, not the other region's listed before it.
        let tracks = [
            track(id: 0, lang: "pt-PT", forced: true, title: "Signs"),
            track(id: 1, lang: "pt-BR", forced: true, title: "Signs"),
            track(id: 2, lang: "en"),
        ]
        XCTAssertEqual(SubtitleAutoResolver.resolve(.init(
            preferredLanguage: "pt-BR", fallbackLanguage: "en", mode: .always, showForced: false,
            trackSignature: .init(source: "embedded", language: "pt-BR", codec: "subrip", label: "Signs", forced: true),
            availableSubtitles: tracks, currentAudioLanguage: "ko"
        )), .select(tracks[1]))

        // File names don't identify a track, but still tell two apart.
        let sidecars = [
            track(id: 0, lang: "nl", forced: true, title: "Film.nl.forced.srt", external: true),
            track(id: 1, lang: "nl", forced: true, title: "Film.nl.signs.forced.srt", external: true),
            track(id: 2, lang: "en"),
        ]
        XCTAssertEqual(SubtitleAutoResolver.resolve(.init(
            preferredLanguage: "nl", fallbackLanguage: "en", mode: .always, showForced: false,
            trackSignature: .init(source: "external", language: "nl", codec: "subrip",
                                  label: "Film.nl.signs.forced.srt", forced: true),
            availableSubtitles: sidecars, currentAudioLanguage: "ko"
        )), .select(sidecars[1]))
    }

    /// The cases every client shares (`Fixtures/SubtitleSelection`).
    func testSharedSubtitleSelectionConformanceCases() throws {
        struct Suite: Decodable { let cases: [Case] }
        struct Case: Decodable {
            let name: String
            let mode: SubtitleMode
            let preferredLanguage: String?
            let fallbackLanguage: String?
            let showForced: Bool
            let audioLanguage: String?
            let trackSignature: SubtitleTrackSignature?
            let tracks: [Track]
            let expectedIndex: Int?
        }
        struct Track: Decodable {
            let index: Int
            let language: String?
            let codec: String
            let source: String
            let title: String?
            let forced, hearingImpaired, burnIn, unplayable: Bool?
        }
        // Apple's answers without a fallback language, which the fallback
        // must leave as they were.
        let knownDifferences = [
            "auto_no_preferred_match_ignores_unrelated_forced_track": "a forced track in any language still starts",
            "auto_no_preferred_match_keeps_audio_language_forced_track": "a forced track in any language still starts",
        ]

        let url = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "subtitle-selection-conformance", withExtension: "json")
        )
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let cases = try decoder.decode(Suite.self, from: Data(contentsOf: url)).cases
        XCTAssertTrue(cases.contains { $0.name.hasPrefix("fallback_") })
        XCTAssertTrue(Set(knownDifferences.keys).isSubset(of: cases.map(\.name)))

        for tc in cases {
            let tracks = tc.tracks.map { fixture in
                track(
                    id: Int64(fixture.index), lang: fixture.language, forced: fixture.forced ?? false,
                    hearingImpaired: fixture.hearingImpaired ?? false, title: fixture.title,
                    // Apple draws embedded VobSub itself; xsub needs the burn-in the case is about.
                    codec: fixture.burnIn == true ? "xsub" : fixture.codec,
                    external: fixture.source == "external", downloaded: fixture.source == "downloaded",
                    unsupported: fixture.unplayable ?? false
                )
            }
            let result = SubtitleAutoResolver.resolve(.init(
                preferredLanguage: tc.preferredLanguage, fallbackLanguage: tc.fallbackLanguage, mode: tc.mode,
                showForced: tc.showForced, trackSignature: tc.trackSignature, availableSubtitles: tracks,
                currentAudioLanguage: tc.audioLanguage
            ))
            // `.noChange` starts the file's default track, which no case has,
            // or else its first forced one.
            let got: Int? = switch result {
            case .select(let selected): Int(selected.trackId)
            case .disable: nil
            case .noChange: tracks.first { $0.isForced && !$0.hasUnsupportedFormat }.map { Int($0.trackId) }
            }
            if let reason = knownDifferences[tc.name] {
                XCTExpectFailure(reason) { XCTAssertEqual(got, tc.expectedIndex, tc.name) }
            } else {
                XCTAssertEqual(got, tc.expectedIndex, "conformance case \(tc.name)")
            }
        }
    }
}
