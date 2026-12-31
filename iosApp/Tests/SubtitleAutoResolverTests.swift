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
        unsupported: Bool = false,
        isDefault: Bool = false
    ) -> PlayerTrack {
        var result = PlayerTrack(
            trackId: id,
            kind: .sub,
            title: title,
            lang: lang,
            codec: codec,
            audioChannelCount: nil,
            bitrate: nil,
            isDefault: isDefault,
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

    // MARK: - No preferred language

    /// There is no language to choose by, in Auto or Always on: only the
    /// forced track in the audio's language starts, never one the file marks
    /// default.
    func testWithoutALanguageOnlyForcedSubtitlesInTheAudioLanguageStart() {
        let english = track(id: 1, lang: "en", isDefault: true)
        let korean = track(id: 2, lang: "ko", forced: true)
        let untagged = track(id: 3, lang: "und", forced: true)
        let fullKorean = track(id: 4, lang: "ko")
        for mode in [nil, .auto, .always] as [SubtitleMode?] {
            func resolve(_ audio: String?, showForced: Bool = true, language: String? = nil,
                         signature: SubtitleTrackSignature? = nil, tracks: [PlayerTrack]? = nil) -> SubtitleAutoSelection {
                SubtitleAutoResolver.resolve(inputs(
                    preferredLanguage: language, mode: mode, showForced: showForced,
                    tracks: tracks ?? [english, fullKorean, korean, untagged], audioLanguage: audio, signature: signature
                ))
            }
            XCTAssertEqual(resolve("kor"), .select(korean))
            // The server reports a language set back to None as empty, and
            // picking an untagged track can save its `und`.
            for none in ["", "und"] {
                XCTAssertEqual(resolve("kor", language: none), .select(korean))
            }
            XCTAssertEqual(resolve("kor", showForced: false), .disable)
            XCTAssertEqual(resolve("kor", tracks: [english, fullKorean]), .disable, "never a full track")
            XCTAssertEqual(resolve("ja"), .disable, "forced Korean is not in the audio's language")
            for unknown in [nil, "", "und"] {
                XCTAssertEqual(resolve(unknown), .disable, "audio in no known language matches nothing")
            }
            XCTAssertEqual(
                resolve("kor", signature: SubtitleTrackSignature(source: "embedded", language: "en", codec: "subrip")),
                .select(english), "a saved track still wins"
            )
        }
    }

    /// Picking a track saves the mode as Always on, so the next episode has
    /// to find that track again even when nothing names it.
    func testAlwaysWithoutALanguageKeepsTheSavedTrack() {
        let english = track(id: 1, lang: "en", title: "English")
        let untagged = track(id: 2, lang: nil, codec: "ass")
        func resolve(_ signature: SubtitleTrackSignature) -> SubtitleAutoSelection {
            SubtitleAutoResolver.resolve(inputs(
                preferredLanguage: nil, mode: .always, showForced: false, tracks: [english, untagged],
                audioLanguage: "ko", signature: signature
            ))
        }
        XCTAssertEqual(resolve(SubtitleTrackSignature(source: "embedded", language: "en", codec: "subrip", label: "English")),
                       .select(english))
        XCTAssertEqual(resolve(SubtitleTrackSignature(source: "embedded", codec: "ass")), .select(untagged))
        XCTAssertEqual(resolve(SubtitleTrackSignature(source: "embedded", codec: "subrip")), .disable,
                       "an untagged pick isn't the English track")
        // A pick another client saved as downloaded isn't an ordinary sidecar,
        // and an untitled pick isn't a commentary.
        let downloaded = SubtitleTrackSignature(source: "downloaded", codec: "subrip")
        let sidecar = track(id: 5, lang: nil, external: true)
        let download = track(id: 6, lang: nil, downloaded: true)
        let commentary = track(id: 7, lang: nil, title: "Commentary", codec: "ass")
        for (signature, tracks, expected) in [
            (downloaded, [sidecar, download], SubtitleAutoSelection.select(download)),
            (downloaded, [sidecar], .disable),
            (SubtitleTrackSignature(source: "embedded", codec: "ass"), [commentary], .disable),
        ] {
            XCTAssertEqual(SubtitleAutoResolver.resolve(inputs(
                preferredLanguage: nil, mode: .always, showForced: false, tracks: tracks, audioLanguage: "ko",
                signature: signature
            )), expected)
        }
        // The same track in a downloaded file, saved with the title the
        // server gives an untitled one.
        for (saved, probed) in [("subrip", "srt"), ("hdmv_pgs_subtitle", "pgssub")] {
            let download = track(id: 4, lang: "und", title: "Track 4 (\(probed))", codec: probed)
            let titled = track(id: 3, lang: "und", title: "Signs", codec: probed)
            for label in [nil, saved.uppercased()] {
                XCTAssertEqual(SubtitleAutoResolver.resolve(inputs(
                    preferredLanguage: nil, mode: .always, showForced: false, tracks: [english, titled, download],
                    audioLanguage: "ko", signature: SubtitleTrackSignature(source: "embedded", codec: saved, label: label)
                )), .select(download))
            }
        }
    }

    /// The server titles an untitled track after its codec, so another
    /// language's track can carry the saved title.
    func testASavedTrackTitledAfterItsCodecIsNotAnotherLanguagesTrack() {
        let korean = track(id: 1, lang: "ko", title: "SUBRIP")
        let untagged = track(id: 2, lang: nil, title: "SUBRIP")
        // Picked while streaming, and in a downloaded file.
        for signature in [
            SubtitleTrackSignature(source: "embedded", codec: "subrip", label: "SUBRIP"),
            SubtitleTrackSignature(source: "embedded", codec: "srt", label: "Track 2 (srt)"),
        ] {
            func resolve(_ tracks: [PlayerTrack]) -> SubtitleAutoSelection {
                SubtitleAutoResolver.resolve(inputs(
                    preferredLanguage: nil, mode: .always, showForced: true, tracks: tracks, audioLanguage: "ko",
                    signature: signature
                ))
            }
            XCTAssertEqual(resolve([korean, untagged]), .select(untagged))
            XCTAssertEqual(resolve([korean]), .disable)
            XCTAssertTrue(SubtitleAutoResolver.savedPickApplies(signature, toPlayerTracks: [korean, untagged]))
            XCTAssertFalse(SubtitleAutoResolver.savedPickApplies(signature, toPlayerTracks: [korean]))
        }
    }

    /// A prepared download turns embedded text into MP4 text and carries ASS
    /// and PGS as sidecar files.
    func testAnUnnamedSavedTrackIsFoundInAPreparedDownload() throws {
        let english = track(id: 1, lang: "en", codec: "mov_text")
        let text = track(id: 2, lang: nil, codec: "mov_text")
        let ass = track(id: 3, lang: nil, title: "External 1", codec: "ass", external: true)
        let pgs = track(id: 4, lang: nil, title: "External 2", codec: "pgssub", external: true)
        for (codec, expected) in [("subrip", text), ("ass", ass), ("ssa", ass), ("hdmv_pgs_subtitle", pgs)] {
            let saved = SubtitleTrackSignature(source: "embedded", codec: codec, label: codec.uppercased())
            func resolve(_ signature: SubtitleTrackSignature?) -> SubtitleAutoSelection {
                SubtitleAutoResolver.resolve(inputs(
                    preferredLanguage: nil, mode: .always, showForced: false, tracks: [english, text, ass, pgs],
                    audioLanguage: "ko", signature: signature
                ))
            }
            XCTAssertEqual(resolve(OfflinePreparedTrackInventory.signature(saved)), .select(expected), codec)
            // In any other file, those are different tracks.
            XCTAssertEqual(resolve(saved), .disable, codec)
        }
        // Neither titled sidecar is the untitled track.
        let titled = ["Signs", "Dialogue"].enumerated().map {
            track(id: Int64($0.offset), lang: nil, title: $0.element, codec: "ass", external: true)
        }
        XCTAssertNil(SubtitleAutoResolver.savedTrack(
            try XCTUnwrap(OfflinePreparedTrackInventory.signature(.init(source: "embedded", codec: "ass", label: "ASS"))),
            in: titled
        ))
        // A labelled pick keeps its format.
        let formats = ["ass", "pgssub"].enumerated().map {
            track(id: Int64($0.offset), lang: "en", title: "English", codec: $0.element, external: true)
        }
        XCTAssertEqual(SubtitleAutoResolver.savedTrack(
            try XCTUnwrap(OfflinePreparedTrackInventory.signature(
                .init(source: "embedded", language: "en", codec: "pgssub", label: "English")
            )),
            in: formats
        ), formats[1])
    }

    func testASavedUntitledTrackIsNotATitledOne() {
        let second = track(id: 2, lang: nil, title: "Track 2 (srt)", codec: "srt")
        let fourth = track(id: 4, lang: nil, title: "Track 4 (srt)", codec: "srt")
        let signs = track(id: 3, lang: nil, title: "Signs & Songs", codec: "srt")
        func resolve(_ label: String, _ tracks: [PlayerTrack]) -> SubtitleAutoSelection {
            SubtitleAutoResolver.resolve(inputs(
                preferredLanguage: nil, mode: .always, showForced: false, tracks: tracks, audioLanguage: "ko",
                signature: SubtitleTrackSignature(source: "embedded", codec: "srt", label: label)
            ))
        }
        XCTAssertEqual(resolve("Track 4 (srt)", [second, signs, fourth]), .select(fourth))
        XCTAssertEqual(resolve("SUBRIP", [signs, fourth]), .select(fourth))
        XCTAssertEqual(resolve("SUBRIP", [signs]), .disable)
        XCTAssertEqual(resolve("External 1", [fourth]), .disable, "an embedded track's own title")
        // `und` names no language, so two such tracks don't share one.
        XCTAssertNil(SubtitleAutoResolver.savedTrack(
            SubtitleTrackSignature(source: "embedded", language: "und", codec: "srt", label: "Dialogue"),
            in: [track(id: 3, lang: "und", title: "Signs", codec: "srt")]
        ))
        // Nor is a titled one another language's track with the same title.
        let koreanSigns = track(id: 5, lang: "ko", title: "Signs", codec: "srt")
        let untaggedSigns = track(id: 6, lang: "und", title: "Signs", codec: "srt")
        for language in [nil, "und"] {
            let saved = SubtitleTrackSignature(source: "embedded", language: language, codec: "srt", label: "Signs")
            XCTAssertEqual(SubtitleAutoResolver.savedTrack(saved, in: [koreanSigns, untaggedSigns]), untaggedSigns)
            XCTAssertNil(SubtitleAutoResolver.savedTrack(saved, in: [koreanSigns]))
            XCTAssertFalse(SubtitleAutoResolver.savedPickApplies(saved, toPlayerTracks: [koreanSigns]))
        }
    }

    func testAnUndefinedDeviceLanguageLeavesTheOthers() {
        let spanish = track(id: 1, lang: "es")
        XCTAssertEqual(SubtitleAutoResolver.resolve(.init(
            preferredLanguage: "und", additionalPreferredLanguages: ["es"], mode: .always, showForced: false,
            disableWhenNoLanguageMatch: true, trackSignature: nil, availableSubtitles: [spanish],
            currentAudioLanguage: "fr"
        )), .select(spanish))
    }

    func testTheSavedSourceBreaksATie() {
        let sidecar = track(id: 1, lang: "en", title: "English", codec: "ass", external: true)
        let embedded = track(id: 2, lang: "en", title: "English", codec: "ass")
        for (source, expected) in [("embedded", embedded), ("external", sidecar)] {
            for tracks in [[sidecar, embedded], [embedded, sidecar]] {
                XCTAssertEqual(SubtitleAutoResolver.savedTrack(
                    SubtitleTrackSignature(source: source, language: "en", codec: "ass", label: "English"), in: tracks
                ), expected)
            }
        }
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

    /// #1652 with #1644: a pick with neither language nor title is found by its
    /// format, forced or not, and as the saved track it beats the fallback.
    func testAnUntitledUntaggedPickCarriesOverTheFallback() {
        for forced in [false, true] {
            for label in ["SUBRIP", "Track 2 (srt)", nil] {
                let tracks = [track(id: 0, lang: nil, forced: forced, title: "SUBRIP"), track(id: 1, lang: "en")]
                XCTAssertEqual(SubtitleAutoResolver.resolve(.init(
                    preferredLanguage: "nl", fallbackLanguage: "en", mode: .always, showForced: false,
                    trackSignature: .init(source: "embedded", codec: "subrip", label: label, forced: forced),
                    availableSubtitles: tracks, currentAudioLanguage: "ko"
                )), .select(tracks[0]), "\(forced) \(label ?? "nil")")
            }
        }
    }

    /// A viewer who picked SDH keeps it when the fallback language starts,
    /// with no Dutch track or only a forced one.
    func testTheFallbackKeepsTheSavedPicksHearingImpairedChoice() {
        let plain = track(id: 0, lang: "en")
        let sdh = track(id: 1, lang: "en", hearingImpaired: true)
        for others in [[], [track(id: 2, lang: "nl", forced: true)]] {
            for (hearingImpaired, label, expected) in [(true, "Dutch", sdh), (false, "Dutch (SDH)", sdh), (false, "Dutch", plain)] {
                XCTAssertEqual(SubtitleAutoResolver.resolve(.init(
                    preferredLanguage: "nl", fallbackLanguage: "en", mode: .auto, showForced: false,
                    trackSignature: .init(source: "embedded", language: "nl", codec: "subrip", label: label,
                                          forced: false, hearingImpaired: hearingImpaired),
                    availableSubtitles: [plain, sdh] + others, currentAudioLanguage: "ko"
                )), .select(expected), "\(hearingImpaired) \(label) \(others.count)")
            }
        }

        func check(_ source: String, _ tracks: [PlayerTrack], starts expected: PlayerTrack, line: UInt = #line) {
            XCTAssertEqual(SubtitleAutoResolver.resolve(.init(
                preferredLanguage: "nl", fallbackLanguage: "en", mode: .auto, showForced: false,
                trackSignature: .init(source: source, language: "nl", codec: "subrip", label: "Dutch",
                                      forced: false, hearingImpaired: true),
                availableSubtitles: tracks, currentAudioLanguage: "ko"
            )), .select(expected), line: line)
        }
        let sidecar = track(id: 3, lang: "en", external: true)
        let sidecarSDH = track(id: 4, lang: "en", hearingImpaired: true, external: true)
        let downloaded = track(id: 5, lang: "en", external: true, downloaded: true)
        let downloadedSDH = track(id: 6, lang: "en", hearingImpaired: true, external: true, downloaded: true)
        // The pick's own source comes first, and another one still offers SDH.
        check("embedded", [plain, sidecarSDH], starts: plain)
        check("embedded", [sidecar, sidecarSDH], starts: sidecarSDH)
        check("external", [plain, sdh], starts: sdh)
        // Downloads are known only once playback starts, so they don't replace
        // a track that already plays.
        check("embedded", [plain, downloadedSDH], starts: plain)
        check("external", [plain, downloadedSDH], starts: plain)
        check("embedded", [track(id: 7, lang: "en", forced: true), downloaded, downloadedSDH], starts: downloadedSDH)
        // Nor is SDH worth a burn-in, unless every track needs one, as PGS does
        // beside a prepared download.
        check("embedded", [plain, track(id: 8, lang: "en", hearingImpaired: true, codec: "xsub")], starts: plain)
        let bitmapSDH = track(id: 10, lang: "en", hearingImpaired: true, codec: "sup", external: true)
        check("embedded", [track(id: 9, lang: "en", codec: "sup", external: true), bitmapSDH], starts: bitmapSDH)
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
