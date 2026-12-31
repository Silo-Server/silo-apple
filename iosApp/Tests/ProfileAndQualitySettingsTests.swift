import XCTest
@testable import Silo

/// Tests for the two things C2c moved onto the canonical settings contract:
/// the shared quality presets (`playback.preferred_quality` +
/// `playback.max_bitrate_kbps`) and the profile-scoped preferences that used
/// to travel as fields on `PUT /profiles/{id}`.
///
/// The preset table is asserted against the *contract*, not against a copy of
/// itself: a preset whose resolution is not a member of the manifest's enum is
/// a permanent `invalid_value` on the server, and the failure would otherwise
/// only show up as a preference that silently stops syncing.
@MainActor
final class ProfileAndQualitySettingsTests: XCTestCase {

    // MARK: - Language catalog

    func testLanguageOptionsUnionContractRuntimeAndExactCurrentValue() {
        let options = PlaybackLanguageOption.options(
            for: .playbackSubtitleLanguage,
            currentValue: "pt-BR",
            runtimeValues: ["eng", "es-MX"]
        ).map(\.code)

        XCTAssertTrue(options.contains("en"))
        XCTAssertFalse(options.contains("eng"), "a true ISO alias must not create a duplicate row")
        XCTAssertTrue(options.contains("te"), "the generated contract floor must be present")
        XCTAssertTrue(options.contains("es-MX"), "deployment-observed region tags must be present")
        XCTAssertTrue(options.contains("pt"), "a base language is not an alias for a region choice")
        XCTAssertTrue(options.contains("pt-BR"), "the exact current wire value must stay selectable")
    }

    func testLegacyOriginalSpellingSharesTheSentinelIdentity() {
        XCTAssertEqual(
            PlaybackLanguageOption.languageIdentity("original"),
            PlaybackLanguageOption.languageIdentity(PlaybackPrefSentinel.originalLanguage)
        )
        XCTAssertEqual(
            PlaybackLanguageOption.languageIdentity("Original"),
            PlaybackLanguageOption.languageIdentity("X-Silo-Original")
        )
    }

    func testUnsetAudioLanguageReadsOriginalLanguage() {
        XCTAssertEqual(
            SettingPresentationMetadata.unsetLabel(for: .playbackAudioLanguage, fallback: "", language: "en"),
            "Original language"
        )
    }

    func testOriginalAudioChoiceUsesTranslatedManifestLabel() {
        XCTAssertEqual(SettingPresentationMetadata.audioLanguageUnsetLabel(language: "es"), "Idioma original")
    }

    /// The audio picker's unset row is "Original language", so the sentinel
    /// in any spelling is that row and never a second one in the list.
    func testOriginalLanguageSentinelIsNotAnAudioLanguageRow() {
        for spelling in ["x-silo-original", "original", "X-Silo-Original"] {
            let options = PlaybackLanguageOption.options(
                for: .playbackAudioLanguage,
                currentValue: spelling,
                runtimeValues: [spelling]
            ).map { $0.code.lowercased() }

            XCTAssertFalse(options.contains("x-silo-original"), spelling)
            XCTAssertFalse(options.contains("original"), spelling)
        }
        XCTAssertEqual(
            PlaybackLanguageOption.label(forCode: "x-silo-original", locale: Locale(identifier: "en")),
            "Original language"
        )
    }

    func testAliasesReplaceTheirCanonicalContractRows() {
        let aliases = [
            "eng": "en",
            "fre": "fr",
            "ger": "de",
            "chi": "zh",
            "mao": "mi",
            "iw": "he",
            "in": "id",
            "ji": "yi",
        ]

        for (alias, canonical) in aliases {
            let options = PlaybackLanguageOption.options(
                for: .playbackAudioLanguage,
                currentValue: alias
            ).map(\.code)

            XCTAssertTrue(options.contains(alias), "the exact current value \(alias) must win")
            XCTAssertFalse(options.contains(canonical), "\(alias) must replace its alias \(canonical)")
        }
    }

    // MARK: - Preset table

    /// The contract's `playback.preferred_quality` members. Spelled out here
    /// rather than read from the generated bindings because the bindings
    /// generate the key list, not each key's enum — so this is the pin that
    /// catches a preset naming a resolution the server would refuse.
    private static let contractResolutions: Set<String> = [
        "auto", "480p", "720p", "1080p", "2160p", "original",
    ]

    func testEveryPresetResolutionIsAContractEnumMember() {
        for preset in SiloQualityPresets.all {
            XCTAssertTrue(
                Self.contractResolutions.contains(preset.resolution),
                "preset \(preset.id) sends resolution \(preset.resolution), which the contract's enum does not define"
            )
        }
    }

    func testEveryPresetBitrateIsWithinTheContractsBounds() {
        for preset in SiloQualityPresets.all {
            guard let bitrate = preset.bitrateKbps else { continue }
            // The manifest declares minimum 100, maximum 200000 on
            // playback.max_bitrate_kbps.
            XCTAssertGreaterThanOrEqual(bitrate, 100, "preset \(preset.id) is below the contract minimum")
            XCTAssertLessThanOrEqual(bitrate, 200_000, "preset \(preset.id) is above the contract maximum")
        }
    }

    /// The preset ids, labels and pairs the web and Android clients ship, in
    /// order. A divergence here is a user seeing "1080p High" mean one thing on
    /// the phone and another in a browser, which is exactly what the shared
    /// table exists to prevent.
    func testPresetTableMatchesTheOtherClients() {
        let expected: [(id: String, label: String, resolution: String, bitrate: Int?)] = [
            ("auto-10mbps", "Auto, up to 10 Mbps", "auto", 10_000),
            ("auto", "Auto, no limit", "auto", nil),
            ("2160p", "4K", "2160p", nil),
            ("1080p-high", "1080p High", "1080p", 10_000),
            ("1080p", "1080p", "1080p", 6_000),
            ("1080p-low", "1080p Low", "1080p", 3_000),
            ("720p-high", "720p High", "720p", 4_000),
            ("720p", "720p", "720p", 2_000),
            ("480p", "480p", "480p", 1_500),
        ]

        XCTAssertEqual(SiloQualityPresets.all.count, expected.count)
        for (actual, want) in zip(SiloQualityPresets.all, expected) {
            XCTAssertEqual(actual.id, want.id)
            XCTAssertEqual(AppLanguage.string(actual.label), want.label, "\(want.id) label")
            XCTAssertEqual(actual.resolution, want.resolution, "\(want.id) resolution")
            XCTAssertEqual(actual.bitrateKbps, want.bitrate, "\(want.id) bitrate")
        }
    }

    func testEveryPresetRoundTripsFromItsStoredPair() {
        for preset in SiloQualityPresets.all {
            let recovered = SiloQualityPresets.preset(
                resolution: preset.resolution,
                bitrateKbps: preset.bitrateKbps
            )
            XCTAssertEqual(recovered?.id, preset.id, "\(preset.id) did not round-trip")
        }
    }

    /// A pair no preset covers must report itself rather than resolve to a
    /// nearby preset: showing "1080p" for a stored 1080p/8000 would tell the
    /// user their cap is 6 Mbps when it is 8.
    func testAPairNoPresetCoversHasNoPresetAndDescribesItself() {
        XCTAssertNil(SiloQualityPresets.preset(resolution: "1080p", bitrateKbps: 8_000))
        XCTAssertEqual(AppLanguage.string(SiloQualityPresets.describe(resolution: "1080p", bitrateKbps: 8_000)), "1080p at 8 Mbps")
        XCTAssertEqual(AppLanguage.string(SiloQualityPresets.describe(resolution: "720p", bitrateKbps: 1_800)), "720p at 1.8 Mbps")
        // A covered pair answers with the preset's own label.
        XCTAssertEqual(AppLanguage.string(SiloQualityPresets.describe(resolution: "720p", bitrateKbps: 4_000)), "720p High")
        XCTAssertEqual(AppLanguage.string(SiloQualityPresets.describe(resolution: "auto", bitrateKbps: 10_000)), "Auto, up to 10 Mbps")
        XCTAssertEqual(AppLanguage.string(SiloQualityPresets.describe(resolution: "auto", bitrateKbps: nil)), "Auto, no limit")
        XCTAssertEqual(AppLanguage.string(SiloQualityPresets.describe(resolution: "2160p", bitrateKbps: nil)), "4K")
    }

    /// Legacy compound spellings reduce to the contract's enum. The bitrate
    /// half is dropped rather than guessed at — the bitrate axis carries it,
    /// and inventing a cap would silently throttle playback.
    func testCompoundLegacyResolutionsNormalizeToContractMembers() {
        XCTAssertEqual(SiloQualityPresets.normalizeResolution("1080p-high"), "1080p")
        XCTAssertEqual(SiloQualityPresets.normalizeResolution("720p-medium"), "720p")
        XCTAssertEqual(SiloQualityPresets.normalizeResolution("1080p-8"), "1080p")
        XCTAssertEqual(SiloQualityPresets.normalizeResolution("4k"), "2160p")
        XCTAssertEqual(SiloQualityPresets.normalizeResolution("uhd"), "2160p")
        XCTAssertEqual(SiloQualityPresets.normalizeResolution("  1080P  "), "1080p")
        // 328p and 420p predate the contract's ladder and have no member.
        XCTAssertEqual(SiloQualityPresets.normalizeResolution("328p"), "auto")
        XCTAssertEqual(SiloQualityPresets.normalizeResolution(nil), "auto")
        XCTAssertEqual(SiloQualityPresets.normalizeResolution(""), "auto")
        XCTAssertEqual(SiloQualityPresets.normalizeResolution("1440p"), "auto")
    }

    // MARK: - Preset writes

    func testApplyingAPresetWritesBothAxes() async throws {
        let harness = try PlayerSettingsHarness()
        let preset = try XCTUnwrap(SiloQualityPresets.preset(id: "720p-high"))

        harness.settings.setQualityPreset(preset)
        await harness.settings.flushPendingDeviceSettings()

        let byKey = harness.transport.writesByKey()
        XCTAssertEqual(byKey[.playbackPreferredQuality]?.value, .string("720p"))
        XCTAssertEqual(byKey[.playbackMaxBitrateKbps]?.value, .int(4_000))
        XCTAssertEqual(harness.settings.currentQualityPreset?.id, "720p-high")
    }

    /// An uncapped preset must send an explicit null, not omit the write:
    /// leaving the previous cap in place would keep throttling a preference the
    /// user just widened.
    func testAnUncappedPresetClearsTheBitrateAxis() async throws {
        let harness = try PlayerSettingsHarness()

        harness.settings.setQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "480p")))
        await harness.settings.flushPendingDeviceSettings()
        harness.transport.reset()

        harness.settings.setQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "2160p")))
        await harness.settings.flushPendingDeviceSettings()

        let byKey = harness.transport.writesByKey()
        XCTAssertEqual(byKey[.playbackPreferredQuality]?.value, .string("2160p"))
        XCTAssertEqual(byKey[.playbackMaxBitrateKbps]?.value, .null)
        XCTAssertNil(harness.settings.maxBitrateKbps)
    }

    /// Every preset must survive a write/read cycle unchanged. This is the
    /// regression that motivated storing the pair: `1080p-high` names 10 Mbps
    /// in the preset table and 20 Mbps in the in-player ladder, so a client
    /// that stored the *id* would reinterpret the user's choice depending on
    /// which table read it back.
    func testEveryPresetSurvivesAServerRoundTrip() async throws {
        for preset in SiloQualityPresets.all {
            let harness = try PlayerSettingsHarness()
            harness.settings.setQualityPreset(preset)
            await harness.settings.flushPendingDeviceSettings()

            let byKey = harness.transport.writesByKey()
            let sentResolution = try XCTUnwrap(byKey[.playbackPreferredQuality]?.value.stringValue)
            let sentBitrate = byKey[.playbackMaxBitrateKbps]?.value.intValue

            // Feed exactly what was sent back as the server's answer.
            harness.transport.effective = [
                .init(
                    key: SettingKey.playbackPreferredQuality.rawValue,
                    value: .string(sentResolution),
                    source: .scope(.profileDevice),
                    scope: .profileDevice
                ),
                .init(
                    key: SettingKey.playbackMaxBitrateKbps.rawValue,
                    value: sentBitrate.map { .int($0) } ?? .null,
                    source: .scope(.profileDevice),
                    scope: .profileDevice
                ),
            ]
            await harness.settings.refreshFromServer()

            XCTAssertEqual(
                harness.settings.currentQualityPreset?.id, preset.id,
                "\(preset.id) did not survive the round trip"
            )
        }
    }

    /// A pair authored elsewhere is adopted verbatim rather than snapped onto
    /// this client's ladder. Quantizing here would rewrite the profile's stored
    /// choice on the next edit made from this device.
    func testAForeignPairIsAdoptedWithoutBeingQuantized() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            .init(
                key: SettingKey.playbackPreferredQuality.rawValue,
                value: .string("1080p"),
                source: .scope(.profile),
                scope: .profile
            ),
            .init(
                key: SettingKey.playbackMaxBitrateKbps.rawValue,
                value: .int(8_000),
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        await harness.settings.refreshFromServer()

        XCTAssertEqual(harness.settings.preferredQualityResolution, "1080p")
        XCTAssertEqual(harness.settings.maxBitrateKbps, 8_000)
        // No preset covers it, so the UI describes the pair rather than
        // showing a preset the user never chose.
        XCTAssertNil(harness.settings.currentQualityPreset)
        XCTAssertEqual(AppLanguage.string(harness.settings.preferredQualityLabel), "1080p at 8 Mbps")
    }

    /// The server spells uncapped as JSON null; the client must read that as
    /// "no cap" rather than as the integer 0, which the contract would refuse.
    func testANullBitrateReadsBackAsUncapped() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            .init(
                key: SettingKey.playbackPreferredQuality.rawValue,
                value: .string("2160p"),
                source: .scope(.profile),
                scope: .profile
            ),
            .init(
                key: SettingKey.playbackMaxBitrateKbps.rawValue,
                value: .null,
                source: .contractDefault
            ),
        ]
        await harness.settings.refreshFromServer()

        XCTAssertNil(harness.settings.maxBitrateKbps)
        XCTAssertEqual(harness.settings.currentQualityPreset?.id, "2160p")
    }

    /// "original" is deprecated but older servers may still store it. It reads
    /// as Auto, with or without a cap, and never as a custom "Original" pair.
    func testAStoredOriginalQualityReadsAsAuto() async throws {
        for (bitrate, label) in [(nil, "Auto"), (6_000, "Auto at 6 Mbps")] as [(Int?, String)] {
            let harness = try PlayerSettingsHarness()
            harness.transport.effective = [
                .init(
                    key: SettingKey.playbackPreferredQuality.rawValue,
                    value: .string("original"),
                    source: .scope(.profile),
                    scope: .profile
                ),
                .init(
                    key: SettingKey.playbackMaxBitrateKbps.rawValue,
                    value: bitrate.map { .int($0) } ?? .null,
                    source: .scope(.profile),
                    scope: .profile
                ),
            ]
            await harness.settings.refreshFromServer()

            XCTAssertEqual(harness.settings.preferredQualityResolution, "auto")
            XCTAssertEqual(harness.settings.preferredQuality, ApplePlaybackQuality.autoId)
            XCTAssertEqual(AppLanguage.string(harness.settings.preferredQualityLabel), label)
            XCTAssertEqual(harness.settings.currentQualityPreset?.id, bitrate == nil ? "auto" : nil)
        }
        XCTAssertNil(SiloQualityPresets.preset(id: "original"))
        XCTAssertEqual(SiloQualityPresets.describe(resolution: "original", bitrateKbps: 6_000),
                       SiloQualityPresets.describe(resolution: "auto", bitrateKbps: 6_000))
        XCTAssertEqual(APIv2QualityPreference(wireValue: "original"), .auto)
        XCTAssertEqual(APIv2QualityPreference(wireValue: "original").wireValue, "auto")
    }

    // MARK: - Resolution and Maximum Bitrate pickers

    private static func qualityRows(
        resolution: String,
        bitrateKbps: Int?,
        scope: SettingScope = .profile
    ) -> [EffectiveSettingValue] {
        [
            .init(
                key: SettingKey.playbackPreferredQuality.rawValue,
                value: .string(resolution),
                source: .scope(scope),
                scope: scope
            ),
            .init(
                key: SettingKey.playbackMaxBitrateKbps.rawValue,
                value: bitrateKbps.map { .int($0) } ?? .null,
                source: .scope(scope),
                scope: scope
            ),
        ]
    }

    /// Each picker writes only its own key, as on the web, so the other one
    /// keeps following the profile. That includes a cap from another client
    /// that no Maximum Bitrate choice covers.
    func testEachQualityPickerWritesOnlyItsOwnKey() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = Self.qualityRows(resolution: "1080p", bitrateKbps: 3_000)
        await harness.settings.refreshFromServer()
        harness.transport.reset()

        harness.settings.setQualityResolution("720p")
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.writes().map(\.key), [.playbackPreferredQuality])
        XCTAssertEqual(harness.transport.writesByKey()[.playbackPreferredQuality]?.value, .string("720p"))
        XCTAssertEqual(harness.transport.writesByKey()[.playbackPreferredQuality]?.scope, .profileDevice)
        XCTAssertTrue(harness.settings.hasDeviceOverride(.resolution))
        XCTAssertFalse(harness.settings.hasDeviceOverride(.maxBitrate), "the profile's 3 Mbps cap still applies")
        XCTAssertEqual(harness.settings.maxBitrateKbps, 3_000)

        harness.transport.reset()
        harness.settings.setMaxBitrateKbps(20_000)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.writes().map(\.key), [.playbackMaxBitrateKbps])
        XCTAssertEqual(harness.transport.writesByKey()[.playbackMaxBitrateKbps]?.value, .int(20_000))
        XCTAssertTrue(harness.settings.hasDeviceOverride(.maxBitrate))

        // "No limit" is an explicit null on this device, so the profile's cap
        // does not come back underneath it.
        harness.transport.reset()
        harness.settings.setMaxBitrateKbps(nil)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.writes().map(\.key), [.playbackMaxBitrateKbps])
        XCTAssertEqual(harness.transport.writesByKey()[.playbackMaxBitrateKbps]?.value, .null)
        XCTAssertNil(harness.settings.maxBitrateKbps)
        XCTAssertEqual(harness.settings.preferredQualityResolution, "720p")
    }

    /// A stored cap no choice covers reads back as itself and is listed in
    /// its place, so the picker can show it selected.
    func testAStoredCapNoChoiceCoversStaysListedAndSelected() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = Self.qualityRows(resolution: "2160p", bitrateKbps: 3_000)
        await harness.settings.refreshFromServer()

        XCTAssertEqual(AppLanguage.string(SiloQualityPresets.resolutionLabel(harness.settings.preferredQualityResolution)), "4K")
        XCTAssertEqual(AppLanguage.string(SiloQualityPresets.bitrateLabel(harness.settings.maxBitrateKbps)), "3 Mbps")
        let choices = SiloQualityPresets.bitrateChoices(including: harness.settings.maxBitrateKbps)
        XCTAssertEqual(
            choices,
            [200_000, 100_000, 60_000, 40_000, 20_000, 15_000, 10_000, 6_000, 4_000, 3_000, 2_000, 1_500]
        )
        XCTAssertEqual(AppLanguage.string(harness.settings.preferredQualityLabel), "4K at 3 Mbps")

        // A cap a choice already covers is not listed twice.
        XCTAssertEqual(SiloQualityPresets.bitrateChoices(including: 6_000), SiloQualityPresets.bitrateChoicesKbps)
        XCTAssertEqual(SiloQualityPresets.bitrateChoices(including: nil), SiloQualityPresets.bitrateChoicesKbps)
        XCTAssertEqual(AppLanguage.string(SiloQualityPresets.bitrateLabel(nil)), "No limit")
    }

    func testEveryResolutionChoiceIsAContractMemberThatRoundTrips() {
        for resolution in SiloQualityPresets.resolutionChoices {
            XCTAssertTrue(Self.contractResolutions.contains(resolution), resolution)
            XCTAssertEqual(SiloQualityPresets.normalizeResolution(resolution), resolution)
        }
        XCTAssertFalse(SiloQualityPresets.resolutionChoices.contains("original"))
    }

    // MARK: - Show Next Up

    /// Off is one more Show Next Up choice. It is offered, read and sent only
    /// where the server defines `playback.next_up_enabled`, and going back to
    /// the profile clears it with the timing.
    func testNextUpOffIsOfferedOnlyWhereTheServerHasIt() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.nextUpEnabledRevision - 1
        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.settings.offersNextUpOff)
        XCTAssertFalse(harness.transport.effectiveCalls().contains { $0.contains(.playbackNextUpEnabled) })
        harness.settings.setNextUpEnabled(false)
        XCTAssertTrue(harness.settings.showsNextUp, "an older server keeps Next Up on")

        harness.transport.revision = SettingKey.nextUpEnabledRevision
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.offersNextUpOff)
        harness.settings.setNextUpEnabled(false)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertFalse(harness.settings.showsNextUp)
        XCTAssertEqual(harness.transport.writesByKey()[.playbackNextUpEnabled]?.value, .bool(false))
        XCTAssertTrue(harness.settings.hasDeviceOverride(.nextUpPrompt))

        // Relaunched before any read: the saved Off still applies, stays on
        // offer, and choosing a time can turn Next Up back on.
        let relaunched = PlayerSettings(
            defaults: harness.defaults,
            flusher: PlayerSettingsFlusher(transport: harness.transport)
        )
        XCTAssertFalse(relaunched.showsNextUp)
        XCTAssertTrue(relaunched.offersNextUpOff)
        relaunched.setNextUpEnabled(true)
        XCTAssertTrue(relaunched.showsNextUp)

        await harness.settings.useProfileSetting(.nextUpPrompt)
        XCTAssertTrue(harness.transport.deletes().contains(.playbackNextUpEnabled))
        XCTAssertTrue(harness.transport.deletes().contains(.playbackNextUpPromptSeconds))
    }

    /// Off saved on a server that stores it isn't left behind as this
    /// device's own value once the server no longer defines the key.
    func testNextUpOffIsNoDeviceValueWhereTheServerLacksTheKey() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.nextUpEnabledRevision
        await harness.settings.refreshFromServer()
        harness.settings.setNextUpEnabled(false)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.settings.hasDeviceOverride(.nextUpPrompt))

        harness.transport.revision = SettingKey.nextUpEnabledRevision - 1
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.showsNextUp)
        XCTAssertFalse(harness.settings.hasDeviceOverride(.nextUpPrompt))

        let relaunched = PlayerSettings(
            defaults: harness.defaults,
            flusher: PlayerSettingsFlusher(transport: harness.transport)
        )
        XCTAssertTrue(relaunched.showsNextUp)
        XCTAssertFalse(relaunched.offersNextUpOff)
    }

    func testNextUpCannotAutoPlayUntilThePreferenceIsKnown() async throws {
        let harness = try PlayerSettingsHarness()
        let settings = harness.settings
        XCTAssertFalse(settings.nextUpChoiceKnown)

        let transport = harness.transport
        transport.effective = [.init(
            key: SettingKey.playbackNextUpEnabled.rawValue,
            value: .bool(true), source: .scope(.profile), scope: .profile
        )]
        await settings.refreshFromServer()
        XCTAssertTrue(settings.nextUpChoiceKnown)

        transport.onEffectiveValues = { [weak transport] keys in
            transport?.effectiveError = keys.contains(.playbackNextUpEnabled)
                ? .transport(description: "offline") : nil
        }
        let discarded = await settings.discardHeldDeviceSettingChanges()
        XCTAssertFalse(discarded)
        XCTAssertFalse(settings.nextUpChoiceKnown, "discard could not verify the profile choice")

        transport.revision = SettingKey.nextUpEnabledRevision - 1
        await settings.refreshFromServer()
        XCTAssertTrue(settings.nextUpChoiceKnown, "older servers keep their original behavior")

        transport.revision = SettingKey.nextUpEnabledRevision
        await settings.refreshFromServer()
        let player = PlayerViewModel(settings: settings)
        defer { player.cleanup() }
        XCTAssertFalse(player.nextUpOffersAutoPlay, "a cached On cannot authorize the next episode")
    }

    func testNextUpDowngradeRetiresAnOffWriteRestoredFromTheJournal() async throws {
        let harness = try PlayerSettingsHarness()
        let journal = InMemoryWriteJournal()
        let key = SettingKey.playbackNextUpEnabled
        let dying = PlayerSettingsFlusher(transport: harness.transport, debounce: .seconds(30), journal: journal)
        dying.enqueue(key, value: .bool(false))

        let settings = PlayerSettings(
            defaults: harness.defaults,
            flusher: PlayerSettingsFlusher(transport: harness.transport, journal: journal)
        )
        harness.transport.effectiveError = .transport(description: "offline")
        await settings.refreshFromServer()
        XCTAssertNotNil(journal.stored[key], "an unanswered read is not a downgrade")

        harness.transport.effectiveError = nil
        harness.transport.revision = SettingKey.nextUpEnabledRevision - 1
        await settings.refreshFromServer()
        XCTAssertNil(journal.stored[key])
        XCTAssertFalse(settings.hasDeviceOverride(.nextUpPrompt))
        XCTAssertTrue(settings.showsNextUp)

        harness.transport.revision = SettingKey.nextUpEnabledRevision
        await settings.refreshFromServer()
        XCTAssertNil(harness.transport.writesByKey()[key])
    }

    func testRemoteInvalidationDuringReadBeforeReplacementDiscardsTheOldAnswer() async throws {
        let harness = try PlayerSettingsHarness()
        let transport = harness.transport
        let settings = PlayerSettings(
            defaults: harness.defaults,
            flusher: PlayerSettingsFlusher(transport: transport, journal: InMemoryWriteJournal())
        )
        let gate = SettingsWriteGate()
        await gate.block()
        transport.nextUpResponseGate = gate
        let refresh = Task { await settings.refreshFromServer() }
        await gate.waitUntilEntered()
        settings.invalidateRemoteSettings()
        await gate.release()
        let old = await refresh.value
        XCTAssertEqual(old, .unavailable)
        let replacement = await settings.refreshFromServer()
        XCTAssertEqual(replacement, .refreshed)
    }

    func testAcknowledgedOffWinsOverAnEarlierNextUpRead() async throws {
        for restored in [false, true] {
            let harness = try PlayerSettingsHarness()
            let key = SettingKey.playbackNextUpEnabled
            let transport = harness.transport
            let journal = InMemoryWriteJournal()
            if restored {
                let dying = PlayerSettingsFlusher(transport: transport, debounce: .seconds(30), journal: journal)
                dying.enqueue(key, value: .bool(false))
            }
            let settings = PlayerSettings(
                defaults: harness.defaults,
                flusher: PlayerSettingsFlusher(transport: transport, journal: journal)
            )
            transport.effective = [.init(
                key: key.rawValue, value: .bool(true), source: .scope(.profile), scope: .profile
            )]
            let gate = SettingsWriteGate()
            await gate.block()
            transport.nextUpResponseGate = gate
            let refresh = Task { await settings.refreshFromServer() }
            await gate.waitUntilEntered()
            if !restored { settings.setNextUpEnabled(false) }
            await settings.flushPendingDeviceSettings()
            XCTAssertEqual(transport.writesByKey()[key]?.value, .bool(false))
            // The in-flight response still contains On. Later reads see the acknowledged Off.
            transport.effective = [.init(
                key: key.rawValue, value: .bool(false), source: .scope(.profileDevice), scope: .profileDevice
            )]
            await gate.release()
            _ = await refresh.value
            XCTAssertFalse(settings.showsNextUp, "restored write: \(restored)")
            XCTAssertTrue(settings.hasDeviceOverride(.nextUpPrompt))
        }
    }

    func testDiscardKeepsOffWhenTheWriteFinishesAsHoldsAreCleared() async throws {
        let harness = try PlayerSettingsHarness()
        let transport = harness.transport
        let flusher = PlayerSettingsFlusher(
            transport: transport, debounce: .seconds(30),
            retryPolicy: .init(maximumAutomaticRetries: 0)
        )
        let settings = PlayerSettings(defaults: harness.defaults, flusher: flusher)
        let key = SettingKey.playbackNextUpEnabled
        transport.effective = [.init(
            key: key.rawValue, value: .bool(true), source: .scope(.profile), scope: .profile
        )]
        await settings.refreshFromServer()
        transport.failNextWrites(1, with: .transport(description: "offline"))
        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        await flusher.flushNow()
        XCTAssertEqual(flusher.heldKeys, [.playerHdrEnabled])

        settings.setNextUpEnabled(false)
        // Complete the queued write before discard returns to the settings model.
        flusher.observeHeldKeys { [weak flusher] keys in
            guard keys.isEmpty, let flusher else { return }
            let finished = XCTestExpectation(description: "Off acknowledged during discard")
            Task.detached {
                await flusher.flushNow()
                finished.fulfill()
            }
            XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 5), .completed)
        }
        let discarded = await settings.discardHeldDeviceSettingChanges()
        XCTAssertTrue(discarded)
        XCTAssertEqual(transport.writesByKey()[key]?.value, .bool(false))
        XCTAssertFalse(settings.showsNextUp)
        XCTAssertTrue(settings.hasDeviceOverride(.nextUpPrompt))
    }

    // MARK: - Cellular quality

    private static func cellularRows(
        resolution: String,
        bitrateKbps: Int?,
        scope: SettingScope = .profile
    ) -> [EffectiveSettingValue] {
        [
            .init(
                key: SettingKey.playbackCellularPreferredQuality.rawValue,
                value: .string(resolution),
                source: .scope(scope),
                scope: scope
            ),
            .init(
                key: SettingKey.playbackCellularMaxBitrateKbps.rawValue,
                value: bitrateKbps.map { .int($0) } ?? .null,
                source: .scope(scope),
                scope: scope
            ),
        ]
    }

    func testTheCellularPairDefaultsToAuto10MbpsPresetAndSavesAPresetAsBothKeys() async throws {
        let harness = try PlayerSettingsHarness()
        XCTAssertEqual(harness.settings.cellularQualityAxes, PlayerSettings.defaultCellularQuality)
        XCTAssertEqual(harness.settings.currentCellularQualityPreset?.id, "auto-10mbps")

        await harness.settings.refreshFromServer()
        harness.transport.reset()
        harness.settings.setCellularQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "auto")))
        await harness.settings.flushPendingDeviceSettings()

        let byKey = harness.transport.writesByKey()
        XCTAssertEqual(byKey[.playbackCellularPreferredQuality]?.value, .string("auto"))
        XCTAssertEqual(byKey[.playbackCellularMaxBitrateKbps]?.value, .null)
        // The same scope as the main pair.
        XCTAssertEqual(byKey[.playbackCellularPreferredQuality]?.scope, .profileDevice)
        XCTAssertEqual(byKey[.playbackCellularMaxBitrateKbps]?.scope, .profileDevice)
        XCTAssertTrue(harness.settings.hasDeviceOverride(.cellularQuality))
        XCTAssertFalse(harness.settings.hasDeviceOverride(.resolution), "the main pair is untouched")
        XCTAssertFalse(harness.settings.hasDeviceOverride(.maxBitrate), "the main pair is untouched")

        // Uncapped survives a relaunch rather than reading back as the 2 Mbps
        // default an absent value means.
        let relaunched = PlayerSettings(
            defaults: harness.defaults,
            flusher: PlayerSettingsFlusher(transport: harness.transport)
        )
        XCTAssertEqual(relaunched.cellularQualityAxes, .auto)
    }

    /// A server older than revision 20 does not define the keys: the pair is
    /// not read, and a change stays on this device, still applied, until the
    /// server serves the keys.
    func testOnAnOlderServerTheCellularPairStaysOnThisDeviceUntilAnUpgrade() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.cellularQualityRevision - 1
        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.transport.effectiveCalls().contains { $0.contains(.playbackCellularPreferredQuality) })

        let preset = try XCTUnwrap(SiloQualityPresets.preset(id: "1080p"))
        harness.settings.setCellularQualityPreset(preset)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.transport.writes().isEmpty, "nothing an older server would refuse is sent")
        XCTAssertFalse(harness.settings.rejectedDeviceSettingChange)
        XCTAssertTrue(harness.settings.heldDeviceSettingKeys.isEmpty)

        await harness.settings.refreshFromServer()
        let stored = AppleQualityAxes(resolution: "1080p", bitrateKbps: 6_000)
        XCTAssertEqual(harness.settings.cellularQualityAxes, stored)
        XCTAssertTrue(harness.settings.hasDeviceOverride(.cellularQuality))
        #if os(iOS)
        XCTAssertEqual(harness.settings.playbackQualityAxes(for: .metered), stored)
        #endif

        // After the upgrade the owed change goes.
        harness.transport.revision = SettingKey.cellularQualityRevision
        await harness.settings.refreshFromServer()
        let byKey = harness.transport.writesByKey()
        XCTAssertEqual(byKey[.playbackCellularPreferredQuality]?.value, .string("1080p"))
        XCTAssertEqual(byKey[.playbackCellularMaxBitrateKbps]?.value, .int(6_000))
    }

    /// Before any read says which revision the server runs (an offline
    /// launch), a change waits rather than risking a refusal.
    func testACellularChangeWaitsForTheServersRevision() async throws {
        let harness = try PlayerSettingsHarness()
        harness.settings.setCellularQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "480p")))
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.transport.writes().isEmpty)

        await harness.settings.refreshFromServer()
        let byKey = harness.transport.writesByKey()
        XCTAssertEqual(byKey[.playbackCellularPreferredQuality]?.value, .string("480p"))
        XCTAssertEqual(byKey[.playbackCellularMaxBitrateKbps]?.value, .int(1_500))
    }

    /// An older server has no profile value to go back to, so "Use Profile
    /// Setting" leaves the contract default and sends nothing.
    func testUsingTheProfileCellularQualityOnAnOlderServerRestoresTheDefault() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.cellularQualityRevision - 1
        await harness.settings.refreshFromServer()
        harness.settings.setCellularQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "480p")))
        await harness.settings.flushPendingDeviceSettings()

        await harness.settings.useProfileSetting(.cellularQuality)

        XCTAssertTrue(harness.transport.deletes().isEmpty)
        XCTAssertTrue(harness.transport.writes().isEmpty)
        XCTAssertEqual(harness.settings.cellularQualityAxes, PlayerSettings.defaultCellularQuality)
        XCTAssertFalse(harness.settings.hasDeviceOverride(.cellularQuality))
    }

    #if os(iOS)
    /// A current server's cellular pair comes from the revision-gated batch,
    /// so the player batch stays readable on servers that predate the pair.
    func testACurrentServersCellularPairIsReadApartFromThePlayerBatch() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = Self.cellularRows(resolution: "480p", bitrateKbps: 1_500)
        await harness.settings.refreshFromServer()

        let calls = harness.transport.effectiveCalls()
        XCTAssertEqual(
            calls.count,
            5,
            "the player batch, gated keys, buffering mode, subtitle brightness, and the live buffer"
        )
        XCTAssertFalse(calls[0].contains(.playbackCellularPreferredQuality))
        XCTAssertTrue(calls.dropFirst().contains(SettingKey.playerCellularQualitySettings + SettingKey.playerNextUpSettings))
        XCTAssertEqual(harness.settings.cellularQualityAxes, AppleQualityAxes(resolution: "480p", bitrateKbps: 1_500))
        XCTAssertFalse(harness.settings.hasDeviceOverride(.cellularQuality), "the profile's value")
    }

    /// When the cellular read fails, this device keeps its pair and whether
    /// that pair is its own.
    func testAMissingCellularAnswerKeepsThisDevicesPair() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = Self.cellularRows(resolution: "1080p", bitrateKbps: 3_000, scope: .profileDevice)
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.hasDeviceOverride(.cellularQuality))

        harness.transport.revision = SettingKey.cellularQualityRevision - 1
        harness.transport.effective = []
        await harness.settings.refreshFromServer()

        XCTAssertEqual(harness.settings.cellularQualityAxes, AppleQualityAxes(resolution: "1080p", bitrateKbps: 3_000))
        XCTAssertTrue(harness.settings.hasDeviceOverride(.cellularQuality))
        XCTAssertEqual(harness.settings.deviceChangedSettingCount, 1, "the pair counts once")
    }

    /// Discarding a held cellular change repaints the server's pair. While
    /// the cellular read fails, the hold stays, as for any other key.
    func testDiscardingAHeldCellularChangeRepaintsTheServersPair() async throws {
        let harness = try PlayerSettingsHarness(retryPolicy: .init(maximumAutomaticRetries: 0))
        let settings = harness.settings
        let transport = harness.transport
        transport.effective = Self.cellularRows(resolution: "480p", bitrateKbps: 1_500)
        await settings.refreshFromServer()

        transport.failNextWrites(100, with: .transport(description: "offline"))
        settings.setCellularQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "1080p")))
        await settings.flushPendingDeviceSettings()
        try await waitUntil("the change is held") {
            Set(settings.heldDeviceSettingKeys).isSuperset(of: SettingKey.playerCellularQualitySettings)
        }
        let edited = AppleQualityAxes(resolution: "1080p", bitrateKbps: 6_000)
        XCTAssertEqual(settings.cellularQualityAxes, edited)

        transport.onEffectiveValues = { [unowned transport] keys in
            transport.effectiveError = keys == SettingKey.playerCellularQualitySettings + SettingKey.playerNextUpSettings
                ? .transport(description: "offline")
                : nil
        }
        let discardedOffline = await settings.discardHeldDeviceSettingChanges()
        XCTAssertFalse(discardedOffline)
        XCTAssertEqual(settings.cellularQualityAxes, edited)
        XCTAssertFalse(settings.heldDeviceSettingKeys.isEmpty, "the change is still held, not silently dropped")

        // Any failure of the cellular read keeps the holds, including one
        // that would mean "no settings at all" if the player batch said it.
        transport.onEffectiveValues = { [unowned transport] keys in
            transport.effectiveError = keys == SettingKey.playerCellularQualitySettings + SettingKey.playerNextUpSettings
                ? .serverUpgradeRequired
                : nil
        }
        let discardedOnUpgradeAnswer = await settings.discardHeldDeviceSettingChanges()
        XCTAssertFalse(discardedOnUpgradeAnswer)
        XCTAssertEqual(settings.cellularQualityAxes, edited)
        XCTAssertFalse(settings.heldDeviceSettingKeys.isEmpty)

        transport.onEffectiveValues = nil
        transport.effectiveError = nil
        let discardedOnline = await settings.discardHeldDeviceSettingChanges()
        XCTAssertTrue(discardedOnline)
        XCTAssertEqual(settings.cellularQualityAxes, AppleQualityAxes(resolution: "480p", bitrateKbps: 1_500))
        try await waitUntil("the hold clears") { settings.heldDeviceSettingKeys.isEmpty }
    }
    #endif

    // MARK: - Live TV buffer

    private static func liveBufferRow(_ seconds: Int, from source: SettingSource) -> EffectiveSettingValue {
        var scope: SettingScope?
        if case .scope(let stored) = source { scope = stored }
        return .init(key: SettingKey.tvLiveBufferSeconds.rawValue, value: .int(seconds), source: source, scope: scope)
    }

    /// The administrator's default applies until this device has a value, and
    /// again once that is deleted.
    func testTheLiveBufferFollowsTheServersDefaultUntilThisDeviceChooses() async throws {
        let harness = try PlayerSettingsHarness()
        let settings = harness.settings
        harness.transport.effective = [Self.liveBufferRow(5, from: .contractDefault)]
        await settings.refreshFromServer()
        XCTAssertEqual(settings.liveBufferSeconds, 5)
        XCTAssertFalse(settings.hasDeviceOverride(.liveBuffer))

        // Automatic is a choice of its own.
        settings.setLiveBufferSeconds(0)
        await settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.writes(), [.init(key: .tvLiveBufferSeconds, value: .int(0), profileId: nil, scope: .profileDevice)])
        XCTAssertTrue(settings.hasDeviceOverride(.liveBuffer))

        harness.transport.effective = [Self.liveBufferRow(7, from: .scope(.profileDevice))]
        await settings.refreshFromServer()
        XCTAssertEqual(settings.liveBufferSeconds, 7, "Another client's number is kept")
        XCTAssertFalse(settings.liveBufferFollowsProfile)

        harness.transport.effective = [Self.liveBufferRow(5, from: .contractDefault)]
        await settings.useProfileSetting(.liveBuffer)
        XCTAssertEqual(harness.transport.scopedDeletes(), [.init(key: .tvLiveBufferSeconds, scope: .profileDevice)])
        XCTAssertEqual(settings.liveBufferSeconds, 5)
        XCTAssertFalse(settings.hasDeviceOverride(.liveBuffer))

        // Under the profile's value the server's default is not what comes next.
        harness.transport.effective = [Self.liveBufferRow(10, from: .scope(.profile))]
        await settings.refreshFromServer()
        XCTAssertEqual(settings.liveBufferSeconds, 10)
        XCTAssertTrue(settings.liveBufferFollowsProfile)
    }

    /// What applies once this device's value is gone is known only while it
    /// has none: the profile can have changed beneath it.
    @MainActor
    func testRemovingTheLiveBufferNamesTheServersDefaultOnlyWhileThatApplies() async throws {
        let harness = try PlayerSettingsHarness()
        let viewModel = SettingsViewModel(playerSettings: harness.settings)
        let useProfile = AppLanguage.string(SettingsViewModel.useProfileSettingLabel)
        let serverDefault = AppLanguage.string(
            .settingsLiveBufferServerDefault(AppLanguage.string(.settingsLiveBufferAutomatic))
        )
        for (row, choice, label) in [
            (Self.liveBufferRow(0, from: .contractDefault), serverDefault, serverDefault),
            (Self.liveBufferRow(5, from: .scope(.profileDevice)), useProfile, AppLanguage.string(.settingsLiveBufferExtra(5))),
            (Self.liveBufferRow(10, from: .scope(.profile)), useProfile, AppLanguage.string(.settingsLiveBufferExtra(10))),
        ] {
            harness.transport.effective = [row]
            await harness.settings.refreshFromServer()
            XCTAssertEqual(AppLanguage.string(viewModel.liveBufferInheritedLabel), choice, "\(row.source)")
            XCTAssertEqual(AppLanguage.string(viewModel.liveBufferLabel), label, "\(row.source)")
        }
    }

    /// Neither an older server nor one that refuses the key loses another
    /// setting over it, and nothing of this device's stays behind.
    func testAServerWithoutTheLiveBufferKeepsTheOtherSettings() async throws {
        for refuses in [false, true] {
            let harness = try PlayerSettingsHarness()
            let hdr = EffectiveSettingValue(key: SettingKey.playerHdrEnabled.rawValue, value: .bool(false), source: .contractDefault)
            harness.transport.effective = [hdr, Self.liveBufferRow(5, from: .scope(.profileDevice))]
            await harness.settings.refreshFromServer()
            XCTAssertTrue(harness.settings.hasDeviceOverride(.liveBuffer))
            harness.settings.setHDREnabled(true)
            await harness.settings.flushPendingDeviceSettings()
            harness.transport.reset()

            if refuses {
                harness.transport.onEffectiveValues = { [weak transport = harness.transport] keys in
                    transport?.effectiveError = keys.contains(.tvLiveBufferSeconds)
                        ? .unknownSetting(key: SettingKey.tvLiveBufferSeconds.rawValue) : nil
                }
            } else {
                harness.transport.revision = SettingKey.liveBufferRevision - 1
            }
            let result = await harness.settings.refreshFromServer()
            XCTAssertEqual(result, .refreshed)
            XCTAssertFalse(harness.settings.hdrEnabled, "The other settings are read")
            XCTAssertEqual(harness.settings.liveBufferSeconds, 0)
            XCTAssertFalse(harness.settings.hasDeviceOverride(.liveBuffer))
            XCTAssertEqual(harness.transport.effectiveCalls().contains { $0.contains(.tvLiveBufferSeconds) }, refuses)
        }
    }

    // MARK: - Channel logos

    /// A viewer turns logos off to spare their screen, so none shows until the
    /// server has said they are on.
    func testChannelLogosStayOffUntilTheServerSaysOtherwise() async throws {
        let harness = try PlayerSettingsHarness()
        let settings = harness.settings
        XCTAssertFalse(settings.showsChannelLogos)
        harness.transport.effective = [
            .init(key: SettingKey.tvOnScreenLogos.rawValue, value: .bool(true), source: .contractDefault),
        ]
        await settings.refreshFromServer()
        XCTAssertTrue(settings.showsChannelLogos)
        XCTAssertFalse(settings.hasDeviceOverride(.channelLogos))
        XCTAssertFalse(PlayerSettings(defaults: harness.defaults).showsChannelLogos, "The next launch has not read it")

    }

    /// The switch counts everywhere, so a value this device has goes with it.
    func testTheChannelLogoSwitchIsSavedForTheProfile() async throws {
        let harness = try PlayerSettingsHarness()
        let settings = harness.settings
        harness.transport.effective = [.init(
            key: SettingKey.tvOnScreenLogos.rawValue, value: .bool(true), source: .scope(.profileDevice), scope: .profileDevice
        )]
        await settings.refreshFromServer()
        XCTAssertTrue(settings.hasDeviceOverride(.channelLogos))

        settings.setShowsChannelLogos(false)
        await settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.writes(), [
            .init(key: .tvOnScreenLogos, value: .bool(false), profileId: nil, scope: .profile),
        ])
        XCTAssertEqual(harness.transport.scopedDeletes(), [.init(key: .tvOnScreenLogos, scope: .profileDevice)])
        XCTAssertFalse(settings.hasDeviceOverride(.channelLogos))
    }

    /// Kept, the edit would replace what the viewer chose elsewhere meanwhile.
    func testAChannelLogoEditIsNotKeptForAnUpgradedServer() async throws {
        let harness = try PlayerSettingsHarness()
        let settings = harness.settings
        let upgraded = harness.transport.revision
        harness.transport.revision = SettingKey.liveBufferRevision - 1
        await settings.refreshFromServer()
        settings.setShowsChannelLogos(true)
        await settings.flushPendingDeviceSettings()
        await settings.refreshFromServer()
        XCTAssertFalse(settings.showsChannelLogos)

        harness.transport.revision = upgraded
        harness.transport.effective = [.init(
            key: SettingKey.tvOnScreenLogos.rawValue, value: .bool(false), source: .scope(.profile), scope: .profile
        )]
        await settings.refreshFromServer()
        await settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.writes(), [])
        XCTAssertFalse(settings.showsChannelLogos)
    }

    func testTheLogoIsDimmedOnlyOverHDRAndDolbyVision() throws {
        let harness = try PlayerSettingsHarness()
        let settings = harness.settings
        for (percent, brightness) in [(60, 0.6), (100, 1), (0, nil)] as [(Int, Double?)] {
            if percent != 60 { settings.channelLogoHDRBrightness = percent }
            XCTAssertEqual(settings.channelLogoBrightness(for: .sdr), 1)
            XCTAssertEqual(settings.channelLogoBrightness(for: .hdr), brightness)
            XCTAssertEqual(settings.channelLogoBrightness(for: .dolbyVision), brightness)
        }
        XCTAssertEqual(PlayerSettings(defaults: harness.defaults).channelLogoHDRBrightness, 0, "Kept for the next launch")
    }

    // MARK: - Buffering quality mode

    private static func bufferingRow(_ mode: BufferingQualityMode, scope: SettingScope = .profile) -> EffectiveSettingValue {
        .init(
            key: SettingKey.playbackBufferingQualityMode.rawValue,
            value: .string(mode.wireValue),
            source: .scope(scope),
            scope: scope
        )
    }

    func testTheBufferingModeDefaultsToAutomaticAndIsSavedForThisDevice() async throws {
        let harness = try PlayerSettingsHarness()
        XCTAssertEqual(harness.settings.bufferingQualityMode, .always)

        await harness.settings.refreshFromServer()
        harness.transport.reset()
        harness.settings.setBufferingQualityMode(.never)
        await harness.settings.flushPendingDeviceSettings()

        let write = try XCTUnwrap(harness.transport.writesByKey()[.playbackBufferingQualityMode])
        XCTAssertEqual(write.value, .string("never"))
        XCTAssertEqual(write.scope, .profileDevice)
        XCTAssertEqual(harness.transport.writes().count, 1, "only the mode is written")
        XCTAssertTrue(harness.settings.hasDeviceOverride(.bufferingQualityMode))

        let relaunched = PlayerSettings(
            defaults: harness.defaults,
            flusher: PlayerSettingsFlusher(transport: harness.transport)
        )
        XCTAssertEqual(relaunched.bufferingQualityMode, .never)
    }

    /// The profile mode applies until this device overrides it.
    func testTheBufferingModeUsesTheProfileValueAndCanClearItsDeviceOverride() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [Self.bufferingRow(.ask)]
        await harness.settings.refreshFromServer()

        XCTAssertEqual(harness.settings.bufferingQualityMode, .ask)
        XCTAssertFalse(harness.settings.hasDeviceOverride(.bufferingQualityMode), "the profile's value")

        // "Use Profile Setting" clears this device's value and reads the
        // profile's back.
        harness.transport.effective = [Self.bufferingRow(.never, scope: .profileDevice)]
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.hasDeviceOverride(.bufferingQualityMode))
        harness.transport.reset()
        harness.transport.effective = [Self.bufferingRow(.ask)]
        await harness.settings.useProfileSetting(.bufferingQualityMode)
        XCTAssertEqual(harness.transport.deletes(), [.playbackBufferingQualityMode])
        XCTAssertEqual(harness.settings.bufferingQualityMode, .ask)
        XCTAssertFalse(harness.settings.hasDeviceOverride(.bufferingQualityMode))
    }

    /// A server whose settings don't define the key plays `always`: the
    /// player uses the default whatever this device chose before, and
    /// Settings hides the row. A server that gains the key shows it again.
    func testAServerWithoutTheBufferingSettingPlaysAutomatically() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [Self.bufferingRow(.never, scope: .profileDevice)]
        await harness.settings.refreshFromServer()
        XCTAssertEqual(harness.settings.bufferingQualityMode, .never)
        XCTAssertFalse(harness.settings.serverLacksBufferingQualityMode)

        harness.transport.revision = SettingKey.playbackBufferingQualityMode.introducedIn - 1
        let result = await harness.settings.refreshFromServer()
        XCTAssertEqual(result, .refreshed, "the player batch still refreshes")
        XCTAssertTrue(harness.settings.serverLacksBufferingQualityMode)
        XCTAssertEqual(harness.settings.bufferingQualityMode, .always)
        let relaunched = PlayerSettings(
            defaults: harness.defaults,
            flusher: PlayerSettingsFlusher(transport: harness.transport)
        )
        XCTAssertEqual(relaunched.bufferingQualityMode, .always, "offline at the next launch too")
        XCTAssertTrue(relaunched.serverLacksBufferingQualityMode, "and the row stays hidden")
        XCTAssertFalse(harness.settings.hasDeviceOverride(.bufferingQualityMode),
                       "the device value it had is not one this server keeps")

        harness.transport.revision = SettingKey.playbackBufferingQualityMode.introducedIn
        harness.transport.effective = [Self.bufferingRow(.ask)]
        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.settings.serverLacksBufferingQualityMode)
        XCTAssertEqual(harness.settings.bufferingQualityMode, .ask)
    }

    /// Once the server is known to lack the setting, a picker still open
    /// stores nothing: playback stays on Automatically.
    func testAServerWithoutTheBufferingSettingTakesNoChoice() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.playbackBufferingQualityMode.introducedIn - 1
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.serverLacksBufferingQualityMode)
        harness.transport.reset()
        harness.settings.setBufferingQualityMode(.never)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.settings.bufferingQualityMode, .always)
        XCTAssertFalse(harness.settings.hasDeviceOverride(.bufferingQualityMode))
        XCTAssertTrue(harness.transport.writes().isEmpty)
    }

    /// The setting is found by its key, not by the manifest revision: a
    /// server that answers the key has it.
    func testTheBufferingSettingIsFoundByItsKey() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.onEffectiveValues = { [unowned transport = harness.transport] keys in
            transport.effectiveError = keys == SettingKey.playerBufferingQualitySettings
                ? .unknownSetting(key: SettingKey.playbackBufferingQualityMode.rawValue)
                : nil
        }
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.serverLacksBufferingQualityMode, "a current revision that refuses the key")
    }

    /// A server that answers the key has the setting, even at a revision
    /// below the one this build records for it: the row shows, and a change
    /// is saved there.
    func testAServerThatAnswersTheKeyHasTheSettingWhateverItsRevision() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.playbackBufferingQualityMode.introducedIn - 2
        harness.transport.alsoDefines = [.playbackBufferingQualityMode]
        harness.transport.effective = [Self.bufferingRow(.ask)]
        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.settings.serverLacksBufferingQualityMode)
        XCTAssertEqual(harness.settings.bufferingQualityMode, .ask)

        harness.transport.reset()
        harness.settings.setBufferingQualityMode(.never)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.writesByKey()[.playbackBufferingQualityMode]?.value, .string("never"))
    }

    /// A server that stops answering the key no longer takes writes to it,
    /// though an earlier read had its row.
    func testAServerThatDropsTheKeyTakesNoWrites() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.playbackBufferingQualityMode.introducedIn - 2
        harness.transport.alsoDefines = [.playbackBufferingQualityMode]
        harness.transport.effective = [Self.bufferingRow(.ask)]
        await harness.settings.refreshFromServer()

        harness.transport.alsoDefines = []
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.serverLacksBufferingQualityMode)
        harness.transport.reset()
        harness.settings.setBufferingQualityMode(.never)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.transport.writes().isEmpty)
    }

    /// An answer that carries a key's row serves that key, whatever revision
    /// it reports; one without the row, from a revision before the key,
    /// doesn't.
    func testAResponseServesAKeyItHasARowFor() {
        let key = SettingKey.playbackBufferingQualityMode
        let older = key.introducedIn - 2
        let withRow = EffectiveSettingValuesResponse(settings: [Self.bufferingRow(.ask)], revision: older)
        XCTAssertTrue(withRow.servesAll([key]))
        XCTAssertFalse(EffectiveSettingValuesResponse(settings: [], revision: older).servesAll([key]))
        XCTAssertTrue(EffectiveSettingValuesResponse(settings: [], revision: key.introducedIn).servesAll([key]))
    }

    /// An older server has no profile value to go back to, so "Use Profile
    /// Setting" leaves the contract default and sends nothing.
    func testUsingTheProfileBufferingModeOnAnOlderServerRestoresTheDefault() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.playbackBufferingQualityMode.introducedIn - 1
        await harness.settings.refreshFromServer()

        await harness.settings.useProfileSetting(.bufferingQualityMode)

        XCTAssertTrue(harness.transport.deletes().isEmpty)
        XCTAssertTrue(harness.transport.writes().isEmpty)
        XCTAssertEqual(harness.settings.bufferingQualityMode, .default)
        XCTAssertFalse(harness.settings.hasDeviceOverride(.bufferingQualityMode))
    }

    /// When the mode's read fails, this device keeps its mode and whether it
    /// is its own.
    func testAFailedBufferingModeReadKeepsThisDevicesMode() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [Self.bufferingRow(.never, scope: .profileDevice)]
        await harness.settings.refreshFromServer()

        harness.transport.onEffectiveValues = { [unowned transport = harness.transport] keys in
            transport.effectiveError = keys == SettingKey.playerBufferingQualitySettings
                ? .transport(description: "offline")
                : nil
        }
        harness.transport.effective = []
        let result = await harness.settings.refreshFromServer()

        XCTAssertEqual(result, .refreshed, "the player batch still refreshes")
        XCTAssertEqual(harness.settings.bufferingQualityMode, .never)
        XCTAssertTrue(harness.settings.hasDeviceOverride(.bufferingQualityMode))
    }

    // MARK: - Profile-scoped writes

    func testSubtitlePrefsAreWrittenAtProfileScope() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        await editor.setSubtitleLanguage("ja")
        await editor.setSubtitleMode(SubtitleMode.always.rawValue)
        await editor.setShowForcedSubtitles(false)

        let byKey = transport.writesByKey()
        XCTAssertEqual(byKey[.playbackSubtitleLanguage]?.value, .string("ja"))
        XCTAssertEqual(byKey[.playbackSubtitleMode]?.value, .string("always"))
        XCTAssertEqual(byKey[.playbackShowForcedSubtitles]?.value, .bool(false))
        XCTAssertEqual(editor.saveState, .saved)
    }

    // MARK: - Always on without a language

    private static func subtitleRows(language: SettingJSONValue, mode: String, scope: SettingScope = .profile) -> [EffectiveSettingValue] {
        [.init(key: SettingKey.playbackSubtitleLanguage.rawValue, value: language, source: .scope(scope), scope: scope),
         .init(key: SettingKey.playbackSubtitleMode.rawValue, value: .string(mode), source: .scope(scope), scope: scope)]
    }

    func testAlwaysOnAsksForALanguageOnlyWhenNoneApplies() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.failReadsWith = .transport(description: "offline")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        // The language that applies can't be read: nothing is asked or saved.
        let unread = await editor.chooseSubtitleMode(.always)
        XCTAssertFalse(unread)
        XCTAssertFalse(editor.lacksSubtitleLanguage)
        XCTAssertEqual(editor.subtitleMode, "auto")
        guard case .failed = editor.saveState else { return XCTFail("the failure must show") }

        transport.failReadsWith = nil
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let asks = await editor.chooseSubtitleMode(.always)
        XCTAssertTrue(asks)
        XCTAssertEqual(editor.subtitleMode, "auto", "closing the list leaves the mode as it was")
        XCTAssertTrue(transport.writes().isEmpty)

        // A profile already without one keeps its settings, whatever the mode.
        for mode in ["off", "auto", "always"] {
            transport.effective = Self.subtitleRows(language: .null, mode: mode)
            await editor.load()
            XCTAssertTrue(editor.lacksSubtitleLanguage)
        }
        XCTAssertTrue(transport.writes().isEmpty)

        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "auto")
        await editor.load()
        let asksWithLanguage = await editor.chooseSubtitleMode(.always)
        XCTAssertFalse(asksWithLanguage)
        XCTAssertEqual(transport.writes().map(\.key), [.playbackSubtitleMode])
        XCTAssertFalse(editor.lacksSubtitleLanguage)
    }

    /// The note goes with the mode shown, without leaving the page.
    func testTheLanguageNoteShowsInAutoAndAlwaysOnOnly() async throws {
        try XCTSkipIf(PlayerSettings.shared.subtitleMatchesSystemAppearance, "System captions hide the note.")
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "always")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        let viewModel = SettingsViewModel(prefs: editor)
        XCTAssertNil(viewModel.subtitleLanguageNote, "nothing is known yet")
        await editor.load()
        XCTAssertNotNil(viewModel.subtitleLanguageNote)
        await editor.setSubtitleMode("off")
        XCTAssertNil(viewModel.subtitleLanguageNote)
        await editor.setSubtitleMode("auto")
        XCTAssertNotNil(viewModel.subtitleLanguageNote)

        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "auto")
        await editor.load()
        XCTAssertNil(viewModel.subtitleLanguageNote)
    }

    /// Closing the list that Always on opened leaves Off as it was.
    func testAlwaysOnAsksForALanguageFromOffToo() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "off")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        let asks = await editor.chooseSubtitleMode(.always)
        XCTAssertTrue(asks)
        XCTAssertEqual(editor.subtitleMode, "off")
        XCTAssertTrue(transport.writes().isEmpty)

        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always")
        await editor.setAlwaysOn(language: "nl")
        XCTAssertEqual(transport.alwaysOnLanguages(), ["nl"])
        XCTAssertEqual(editor.subtitleMode, "always")
    }

    /// Settings loads again with a device language over a profile without one.
    /// When that read fails, the language still applies.
    func testReloadingKeepsTheLanguageThatAppliesWhenTheReadFails() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "auto", scope: .profileDevice)
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.seed(from: nil)
        await editor.load()
        XCTAssertEqual(editor.subtitleLanguage, "nl")

        transport.failReadsWith = .transport(description: "offline")
        editor.seed(from: nil)
        await editor.load()
        XCTAssertEqual(editor.subtitleLanguage, "nl")
        XCTAssertFalse(editor.lacksSubtitleLanguage)
    }

    /// Saving a language isn't a read: the profile's other values still show.
    func testSavingALanguageBeforeTheFirstReadKeepsTheProfilesOtherValues() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.failReadsWith = .transport(description: "offline")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.setSubtitleLanguage("nl")
        editor.seed(from: UserProfile(
            id: "p", name: "P", avatarEmoji: nil, hasPin: false, isChild: false,
            subtitleLanguage: "nl", subtitleMode: "off"
        ))
        await editor.load()
        XCTAssertEqual(editor.subtitleMode, "off")
    }

    /// A chosen language that couldn't be saved yet isn't asked for again: it
    /// goes along with Always on.
    func testAlwaysOnTakesAHeldLanguageAlong() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.failWritesWith = .transport(description: "offline")
        await editor.setSubtitleLanguage("nl")
        XCTAssertEqual(editor.saveState, .held)

        // Try Again sends only the language, so the lost mode must show.
        transport.failAlwaysOnWith = .transport(description: "offline")
        _ = await editor.chooseSubtitleMode(.always)
        XCTAssertEqual(editor.subtitleMode, "auto")
        XCTAssertTrue(editor.hasHeldChanges)
        guard case .failed = editor.saveState else { return XCTFail("the failure must show") }

        transport.failAlwaysOnWith = nil
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always")
        let asks = await editor.chooseSubtitleMode(.always)
        XCTAssertFalse(asks)
        XCTAssertEqual(transport.alwaysOnLanguages(), ["nl", "nl"])
        XCTAssertFalse(editor.hasHeldChanges)
        XCTAssertEqual(editor.subtitleMode, "always")
    }

    /// Edits and retries made while the pair is on its way.
    func testChangesDuringTheAlwaysOnSaveKeepTheirOrder() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()

        // Off chosen meanwhile survives the pair's failure.
        transport.failAlwaysOnWith = .transport(description: "offline")
        transport.duringAlwaysOn = { await editor.setSubtitleMode("off") }
        await editor.setAlwaysOn(language: "nl")
        XCTAssertEqual(transport.writes().map(\.value), [.string("off")])
        XCTAssertEqual(editor.subtitleMode, "off")

        // Trying an older held mode again doesn't undo the pair.
        transport.duringAlwaysOn = nil
        transport.failWritesWith = .transport(description: "offline")
        await editor.setSubtitleMode("auto")
        XCTAssertTrue(editor.hasHeldChanges)
        transport.failWritesWith = nil
        transport.failAlwaysOnWith = nil
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always")
        let sent = transport.writes().count
        transport.duringAlwaysOn = { await editor.retryHeldChanges() }
        await editor.setAlwaysOn(language: "nl")
        XCTAssertEqual(transport.writes().count, sent)
        XCTAssertEqual(editor.subtitleMode, "always")
        XCTAssertFalse(editor.hasHeldChanges)
    }

    /// The pair doesn't touch the fallback language, so Try Again sends it.
    func testTryingAgainDuringTheAlwaysOnSaveSendsTheFallbackLanguage() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.failWritesWith = .transport(description: "offline")
        await editor.setSubtitleFallbackLanguage("en")
        XCTAssertTrue(editor.hasHeldChanges)

        transport.failWritesWith = nil
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always")
        let sent = transport.writes().count
        transport.duringAlwaysOn = { await editor.retryHeldChanges() }
        await editor.setAlwaysOn(language: "nl")
        XCTAssertEqual(transport.writes().dropFirst(sent).map(\.value), [.string("en")])
        XCTAssertFalse(editor.hasHeldChanges)
    }

    /// Always on waits for the first read to say which language applies. A mode
    /// chosen meanwhile is newer, so nothing is asked and Always on isn't sent.
    func testAModeChosenDuringTheLanguageReadWins() async throws {
        for language in [SettingJSONValue.null, .string("nl")] {
            let transport = FakeProfileSettingsTransport()
            transport.effective = Self.subtitleRows(language: language, mode: "auto")
            let editor = ProfilePrefsEditor(writer: Self.writer(transport))
            transport.duringNextRead = { await editor.setSubtitleMode("off") }
            let asks = await editor.chooseSubtitleMode(.always)
            XCTAssertFalse(asks)
            XCTAssertEqual(transport.writes().map(\.value), [.string("off")])
            XCTAssertEqual(editor.subtitleMode, "off")
        }
    }

    /// A mode that couldn't be sent stays owed. Once the newer pair is saved,
    /// sending the owed mode would undo it.
    func testAnOwedModeIsNotSentAfterTheAlwaysOnSave() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.setWriteFailure(.profileRequired, for: .playbackSubtitleMode)
        await editor.setSubtitleMode("off")

        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always")
        await editor.setAlwaysOn(language: "nl")
        XCTAssertEqual(transport.writes().count, 2, "sent once on its own and once before the pair")
        XCTAssertEqual(transport.alwaysOnLanguages(), ["nl"])
        XCTAssertEqual(editor.subtitleMode, "always")
        XCTAssertEqual(editor.saveState, .saved)
    }

    /// The language is still being sent when Always on is chosen, and then
    /// fails. Always on must not be saved without it.
    func testAlwaysOnTakesALanguageStillBeingSentAlong() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.setWriteFailure(.transport(description: "offline"), for: .playbackSubtitleLanguage)
        await transport.writeGate.block(.string("nl"))
        let language = Task { await editor.setSubtitleLanguage("nl") }
        await transport.writeGate.waitUntilEntered(.string("nl"))

        let asks = await editor.chooseSubtitleMode(.always)
        XCTAssertFalse(asks)
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always")
        await transport.writeGate.release(.string("nl"))
        await language.value
        XCTAssertFalse(transport.writes().contains { $0.key == .playbackSubtitleMode })
        XCTAssertEqual(transport.alwaysOnLanguages(), ["nl"])
        XCTAssertEqual(editor.subtitleMode, "always")
        XCTAssertFalse(editor.hasHeldChanges)
    }

    /// The server saved the pair but its answer was lost. The read that follows
    /// shows both, so nothing older is kept to undo it.
    func testAPairWhoseAnswerWasLostCountsAsSaved() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.failWritesWith = .transport(description: "offline")
        await editor.setSubtitleMode("off")
        XCTAssertTrue(editor.hasHeldChanges)
        transport.failWritesWith = nil

        transport.failAlwaysOnWith = .transport(description: "lost")
        transport.duringAlwaysOn = {
            transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always")
        }
        // An unrelated change during that read doesn't get in its way.
        transport.duringNextRead = { await editor.setShowForcedSubtitles(false) }
        await editor.setAlwaysOn(language: "nl")
        XCTAssertFalse(editor.hasHeldChanges)
        XCTAssertEqual(editor.subtitleLanguage, "nl")
        XCTAssertEqual(editor.subtitleMode, "always")
        XCTAssertEqual(editor.saveState, .saved)
    }

    /// Device overrides already show the same values, so reading them doesn't
    /// prove that the profile was saved.
    func testOverridesDoNotConfirmAFailedPair() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always", scope: .profileDevice)
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.failWritesWith = .transport(description: "offline")
        await editor.setSubtitleMode("off")
        await editor.setSubtitleLanguage(PlaybackPrefSentinel.none)

        transport.failAlwaysOnWith = .transport(description: "offline")
        await editor.setAlwaysOn(language: "nl")
        XCTAssertTrue(editor.hasHeldChanges)
        XCTAssertEqual(transport.deviceDeletes(), [], "the overrides stay")
        guard case .failed = editor.saveState else { return XCTFail("the failure must show") }
    }

    func testThePairFinishesAnEarlierDeviceCleanup() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.failDeviceDeletesWith = .transport(description: "offline")
        await editor.setSubtitleMode("off")
        XCTAssertTrue(editor.hasHeldChanges)

        transport.failDeviceDeletesWith = nil
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always")
        await editor.setAlwaysOn(language: "nl")
        XCTAssertFalse(editor.hasHeldChanges)
        XCTAssertEqual(editor.saveState, .saved)
    }

    /// Off then Always on before the first read is done: Off landing during the
    /// read is not a newer choice.
    func testAnOlderModeLandingDuringTheLanguageReadKeepsAlwaysOn() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "off")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await transport.writeGate.block(.string("off"))
        let off = Task { await editor.setSubtitleMode("off") }
        await transport.writeGate.waitUntilEntered(.string("off"))
        transport.duringNextRead = {
            await transport.writeGate.release(.string("off"))
            await off.value
        }
        let asks = await editor.chooseSubtitleMode(.always)
        XCTAssertTrue(asks)
    }

    func testANewLanguageReplacesTheOneWaitingWithAlwaysOn() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        await transport.writeGate.block(.string("nl"))
        let dutch = Task { await editor.setSubtitleLanguage("nl") }
        await transport.writeGate.waitUntilEntered(.string("nl"))
        _ = await editor.chooseSubtitleMode(.always)
        await editor.setSubtitleLanguage("de")

        transport.effective = Self.subtitleRows(language: .string("de"), mode: "always")
        await transport.writeGate.release(.string("nl"))
        await dutch.value
        XCTAssertEqual(transport.alwaysOnLanguages(), ["de"])
        XCTAssertEqual(transport.writes().map(\.value), [.string("nl")])
        XCTAssertEqual(editor.subtitleLanguage, "de")
        XCTAssertEqual(editor.subtitleMode, "always")
    }

    /// The last confirmed values can be out of date: a held change may have
    /// reached the server without its answer.
    func testHeldChangesAreNotMistakenForWhatTheServerHas() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.failWritesWith = .transport(description: "lost")
        await editor.setSubtitleLanguage(PlaybackPrefSentinel.none)
        await editor.setSubtitleLanguage("nl")
        transport.failWritesWith = nil
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always")
        _ = await editor.chooseSubtitleMode(.always)
        XCTAssertEqual(transport.alwaysOnLanguages(), ["nl"], "the language goes along")
        XCTAssertEqual(editor.saveState, .saved)

        // The server last had both, but neither the pair nor the read after it
        // gets an answer now.
        transport.failWritesWith = .transport(description: "lost")
        await editor.setSubtitleMode("off")
        transport.failAlwaysOnWith = .transport(description: "offline")
        transport.failReadsWith = .transport(description: "offline")
        await editor.setAlwaysOn(language: "nl")
        XCTAssertTrue(editor.hasHeldChanges)
        guard case .failed = editor.saveState else { return XCTFail("the failure must show") }
    }

    /// Off was owed from before. Choosing it again while the pair is sent is a
    /// new choice, though the value is the same.
    func testChoosingAnOwedModeAgainDuringTheAlwaysOnSaveWins() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.setWriteFailure(.profileRequired, for: .playbackSubtitleMode)
        await editor.setSubtitleMode("off")

        transport.duringAlwaysOn = {
            transport.setWriteFailure(nil, for: .playbackSubtitleMode)
            transport.effective = Self.subtitleRows(language: .string("nl"), mode: "off")
            await editor.setSubtitleMode("auto")
            await editor.setSubtitleMode("off")
        }
        await editor.setAlwaysOn(language: "nl")
        XCTAssertEqual(transport.completedWrites().map(\.value), [.string("off")])
        XCTAssertEqual(editor.subtitleMode, "off")
    }

    /// The language still shows None while the pair waits behind another save.
    /// Choosing None then means none.
    func testChoosingTheShownNoneCancelsAWaitingPair() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        await transport.writeGate.block(.bool(false))
        let forced = Task { await editor.setShowForcedSubtitles(false) }
        await transport.writeGate.waitUntilEntered(.bool(false))
        await editor.setAlwaysOn(language: "nl")
        XCTAssertTrue(editor.isSavingAlwaysOn)
        await editor.setSubtitleLanguage(PlaybackPrefSentinel.none)

        await transport.writeGate.release(.bool(false))
        await forced.value
        XCTAssertEqual(transport.alwaysOnLanguages(), [])
        XCTAssertEqual(editor.subtitleMode, "auto")
    }

    func testChoosingTheShownNoneWhileThePairIsSentWins() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.duringAlwaysOn = {
            transport.effective = Self.subtitleRows(language: .null, mode: "always")
            await editor.setSubtitleLanguage(PlaybackPrefSentinel.none)
        }
        await editor.setAlwaysOn(language: "nl")
        XCTAssertEqual(transport.writes().map(\.value), [.null])
        XCTAssertEqual(editor.subtitleLanguage, PlaybackPrefSentinel.none)
        XCTAssertEqual(editor.subtitleMode, "always")
    }

    /// The pair was saved, but its answer and the read after it were lost. Off,
    /// chosen meanwhile, is saved, and the language is read again.
    func testANewerModeAfterALostPairStillShowsItsLanguage() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.failAlwaysOnWith = .transport(description: "lost")
        transport.duringAlwaysOn = {
            transport.failReadsWith = .transport(description: "offline")
            transport.duringNextRead = {
                transport.failReadsWith = nil
                transport.effective = Self.subtitleRows(language: .string("nl"), mode: "off")
            }
            await editor.setSubtitleMode("off")
        }
        await editor.setAlwaysOn(language: "nl")
        XCTAssertEqual(transport.writes().map(\.value), [.string("off")])
        XCTAssertEqual(editor.subtitleMode, "off")
        XCTAssertEqual(editor.subtitleLanguage, "nl")
        XCTAssertEqual(editor.saveState, .saved)
    }

    /// Another profile's read says nothing about the pair that was lost.
    func testAnotherProfilesReadDoesNotSettleALostPair() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.bindProfile(id: "a")
        await editor.load()
        transport.failAlwaysOnWith = .transport(description: "lost")
        transport.failReadsWith = .transport(description: "offline")
        await editor.setAlwaysOn(language: "nl")

        transport.failReadsWith = nil
        editor.bindProfile(id: "b")
        await editor.load()
        editor.bindProfile(id: "a")
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "off")
        await editor.setSubtitleMode("off")
        XCTAssertEqual(editor.subtitleLanguage, "nl")
    }

    func testAModeChosenAfterALostPairShowsItsLanguage() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.failAlwaysOnWith = .transport(description: "lost")
        transport.failReadsWith = .transport(description: "offline")
        await editor.setAlwaysOn(language: "nl")
        guard case .failed = editor.saveState else { return XCTFail("the failure must show") }

        transport.failReadsWith = nil
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "off")
        await editor.setSubtitleMode("off")
        XCTAssertEqual(editor.subtitleLanguage, "nl")
        XCTAssertEqual(editor.subtitleMode, "off")
        let reads = transport.effectiveCalls().count
        await editor.setSubtitleMode("auto")
        XCTAssertEqual(transport.effectiveCalls().count, reads, "read again only once")
    }

    /// Choosing a value another profile already shows saves nothing there.
    func testAPairBeingSentDoesNotAffectAnotherProfilesChoices() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.bindProfile(id: "a")
        await editor.load()
        transport.duringAlwaysOn = {
            editor.bindProfile(id: "b")
            await editor.load()
            await editor.setSubtitleLanguage(PlaybackPrefSentinel.none)
            await editor.setSubtitleMode("auto")
        }
        await editor.setAlwaysOn(language: "nl")
        XCTAssertTrue(transport.writes().isEmpty)
    }

    func testDiscardingTheLanguageDropsAPairThatWaitsWithIt() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.setWriteFailure(.transport(description: "offline"), for: .playbackSubtitleLanguage)
        await editor.setSubtitleLanguage("nl")
        XCTAssertTrue(editor.hasHeldChanges)

        await transport.writeGate.block(.bool(false))
        let forced = Task { await editor.setShowForcedSubtitles(false) }
        await transport.writeGate.waitUntilEntered(.bool(false))
        _ = await editor.chooseSubtitleMode(.always)
        XCTAssertTrue(editor.isSavingAlwaysOn)
        await editor.discardHeldChanges()
        await transport.writeGate.release(.bool(false))
        await forced.value
        XCTAssertEqual(transport.alwaysOnLanguages(), [])
        XCTAssertEqual(editor.subtitleLanguage, PlaybackPrefSentinel.none)
        XCTAssertEqual(editor.subtitleMode, "auto")
    }

    /// The fallback language has a None of its own, which says nothing about
    /// the language chosen for Always on.
    func testClearingTheFallbackLanguageKeepsAPairThatWaits() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto") + [
            .init(key: SettingKey.playbackSubtitleFallbackLanguage.rawValue, value: .string("en"),
                  source: .scope(.profile), scope: .profile)]
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        XCTAssertTrue(editor.lacksSubtitleLanguage)
        XCTAssertFalse(editor.usesSubtitleFallbackLanguage)

        transport.duringAlwaysOn = {
            transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always")
        }
        await transport.writeGate.block(.bool(false))
        let forced = Task { await editor.setShowForcedSubtitles(false) }
        await transport.writeGate.waitUntilEntered(.bool(false))
        await editor.setAlwaysOn(language: "nl")
        XCTAssertTrue(editor.isSavingAlwaysOn)
        await editor.setSubtitleFallbackLanguage(PlaybackPrefSentinel.none)
        await transport.writeGate.release(.bool(false))
        await forced.value

        XCTAssertEqual(transport.alwaysOnLanguages(), ["nl"])
        XCTAssertEqual(editor.subtitleMode, "always")
        XCTAssertTrue(editor.usesSubtitleFallbackLanguage)
        XCTAssertFalse(editor.lacksSubtitleLanguage)
        XCTAssertEqual(transport.writesByKey()[.playbackSubtitleFallbackLanguage]?.value, .null)
    }

    /// The first read ends after another profile's settings opened.
    func testAlwaysOnIsNotSavedToAProfileOpenedMeanwhile() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.bindProfile(id: "a")
        transport.duringNextRead = {
            editor.bindProfile(id: "b")
            transport.effective = Self.subtitleRows(language: .string("de"), mode: "auto")
            await editor.load()
        }
        let asks = await editor.chooseSubtitleMode(.always)
        XCTAssertFalse(asks)
        XCTAssertEqual(editor.subtitleLanguage, "de", "the late read is the other profile's")
        XCTAssertTrue(transport.writes().isEmpty)
        XCTAssertEqual(transport.alwaysOnLanguages(), [])
    }

    /// The pair was saved without an answer. A language chosen while that is
    /// checked is newer, and the older held Off is still settled by the pair.
    func testALanguageChosenWhileALostPairIsCheckedKeepsAlwaysOn() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.failWritesWith = .transport(description: "offline")
        await editor.setSubtitleMode("off")
        transport.failWritesWith = nil

        transport.failAlwaysOnWith = .transport(description: "lost")
        transport.duringAlwaysOn = {
            transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always")
            transport.duringNextRead = {
                transport.effective = Self.subtitleRows(language: .string("de"), mode: "always")
                await editor.setSubtitleLanguage("de")
            }
        }
        await editor.setAlwaysOn(language: "nl")
        XCTAssertFalse(editor.hasHeldChanges)
        XCTAssertEqual(transport.completedWrites().map(\.value), [.string("de")])
        XCTAssertEqual(editor.subtitleLanguage, "de")
        XCTAssertEqual(editor.subtitleMode, "always")
    }

    func testAnOwedModeIsKeptWhenTheAlwaysOnSaveFails() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.setWriteFailure(.profileRequired, for: .playbackSubtitleMode)
        await editor.setSubtitleMode("off")
        transport.failAlwaysOnWith = .transport(description: "offline")
        await editor.setAlwaysOn(language: "nl")
        XCTAssertEqual(editor.subtitleMode, "off")

        transport.setWriteFailure(nil, for: .playbackSubtitleMode)
        await editor.setShowForcedSubtitles(false)
        XCTAssertTrue(transport.completedWrites().contains { $0.value == .string("off") })
    }

    func testAlwaysOnAndItsLanguageAreSavedTogether() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()

        transport.failAlwaysOnWith = .transport(description: "offline")
        await editor.setAlwaysOn(language: "nl")
        XCTAssertEqual(editor.subtitleLanguage, PlaybackPrefSentinel.none)
        XCTAssertEqual(editor.subtitleMode, "auto")
        XCTAssertFalse(editor.hasHeldChanges, "a failed pair is dropped, not retried later")
        guard case .failed = editor.saveState else { return XCTFail("the failure must show: \(String(describing: editor.saveState))") }

        transport.failAlwaysOnWith = nil
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "always")
        await editor.setAlwaysOn(language: "nl")
        XCTAssertEqual(transport.alwaysOnLanguages(), ["nl", "nl"])
        XCTAssertTrue(transport.writes().isEmpty, "never one setting without the other")
        XCTAssertEqual(editor.subtitleLanguage, "nl")
        XCTAssertEqual(editor.subtitleMode, "always")
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertEqual(Set(transport.deviceDeletes()), [.playbackSubtitleLanguage, .playbackSubtitleMode],
                       "a stale device value would hide the new ones")
    }

    /// "No preference" is the contract's null. The legacy profile endpoint
    /// spelled it as the empty string, which the `language_tag` validator
    /// rejects outright — so sending "" here would be a permanent
    /// `invalid_value`.
    func testNoLanguagePreferenceIsSentAsNullNotAnEmptyString() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        // The fields start at the sentinel, so choose a language first.
        await editor.setSubtitleLanguage("ja")
        await editor.setSubtitleLanguage(PlaybackPrefSentinel.none)
        await editor.setPreferredMetadataLanguage("ja")
        await editor.setPreferredMetadataLanguage(PlaybackPrefSentinel.none)

        let byKey = transport.writesByKey()
        XCTAssertEqual(byKey[.playbackSubtitleLanguage]?.value, .null)
        XCTAssertEqual(byKey[.catalogMetadataLanguage]?.value, .null)
        for write in transport.writes() {
            XCTAssertNotEqual(write.value, .string(""), "\(write.key.rawValue) sent an empty language tag")
        }
    }

    func testMetadataLanguageIsWrittenAtProfileScope() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        await editor.setPreferredMetadataLanguage("de")

        XCTAssertEqual(transport.writesByKey()[.catalogMetadataLanguage]?.value, .string("de"))
        XCTAssertEqual(editor.saveState, .saved)
    }

    /// The spoken-language picker must NOT write here. It is a device-scoped
    /// setting, and the contract resolves `profile_device` above `profile` —
    /// so a profile write would be shadowed by this device's own row and look
    /// like it never saved. Old Apple builds already wrote those device rows,
    /// so the shadowing is real on existing installs.
    func testProfileScopeNeverWritesTheAudioLanguage() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        await editor.setSubtitleLanguage("fr")
        await editor.setPreferredMetadataLanguage("fr")

        XCTAssertFalse(
            transport.writes().contains { $0.key == .playbackAudioLanguage },
            "playback.audio_language is device-scoped; a profile write would be shadowed by the device row"
        )
        XCTAssertFalse(ProfileSettingKeys.all.contains(.playbackAudioLanguage))
    }

    /// The only no-op filter left: re-selecting what a control shows is not
    /// an edit. For the metadata language it also keeps the cached overviews
    /// from being flushed for nothing.
    func testChoosingTheShownValueSendsNothing() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = [
            .init(key: SettingKey.playbackSubtitleLanguage.rawValue, value: .string("es"),
                  source: .scope(.profile), scope: .profile),
            .init(key: SettingKey.playbackSubtitleMode.rawValue, value: .string("off"),
                  source: .scope(.profile), scope: .profile),
            .init(key: SettingKey.playbackShowForcedSubtitles.rawValue, value: .bool(false),
                  source: .scope(.profile), scope: .profile),
            .init(key: SettingKey.catalogMetadataLanguage.rawValue, value: .string("it"),
                  source: .scope(.profile), scope: .profile),
        ]
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()

        await editor.setSubtitleLanguage("es")
        await editor.setSubtitleMode(SubtitleMode.off.rawValue)
        await editor.setShowForcedSubtitles(false)
        await editor.setPreferredMetadataLanguage("it")

        XCTAssertTrue(transport.writes().isEmpty)
        XCTAssertNil(editor.saveState)
    }

    func testEveryProfileKeyIsReadInOneBatch() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        await editor.load()

        // The fallback subtitle language is newer than the oldest supported server.
        XCTAssertEqual(transport.effectiveCalls(), [ProfileSettingKeys.all, [.playbackSubtitleFallbackLanguage]],
                       "the screen must not fan out one call per key")
    }

    func testAnOlderServerHidesTheFallbackSubtitleLanguageAndKeepsTheRest() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.revision = SettingKey.playbackSubtitleFallbackLanguage.introducedIn - 1
        transport.effective = [.init(key: SettingKey.playbackSubtitleLanguage.rawValue, value: .string("nl"),
                                     source: .scope(.profile), scope: .profile)]
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        await editor.load()

        XCTAssertEqual(transport.effectiveCalls(), [ProfileSettingKeys.all], "an unknown key refuses its whole batch")
        XCTAssertFalse(editor.offersSubtitleFallbackLanguage)
        XCTAssertFalse(editor.serverUpgradeRequired)
        XCTAssertEqual(editor.subtitleLanguage, "nl")
    }

    func testFallbackSubtitleLanguageIsReadAndWrittenAtProfileScope() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = [.init(key: SettingKey.playbackSubtitleFallbackLanguage.rawValue, value: .string("en"),
                                     source: .scope(.profile), scope: .profile)]
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        XCTAssertTrue(editor.offersSubtitleFallbackLanguage)
        XCTAssertEqual(editor.subtitleFallbackLanguage, "en")

        await editor.setSubtitleFallbackLanguage("fr")
        await editor.setSubtitleFallbackLanguage(PlaybackPrefSentinel.none)

        XCTAssertEqual(transport.writes().map(\.key), [.playbackSubtitleFallbackLanguage, .playbackSubtitleFallbackLanguage])
        XCTAssertEqual(transport.writes().map(\.value), [.string("fr"), .null])
        XCTAssertEqual(editor.saveState, .saved)

        // The fallback's own read failing keeps the row and the other settings.
        transport.effective.append(.init(key: SettingKey.playbackSubtitleMode.rawValue, value: .string("always"),
                                         source: .scope(.profile), scope: .profile))
        transport.failReadsOf = .playbackSubtitleFallbackLanguage
        await editor.load()
        XCTAssertTrue(editor.offersSubtitleFallbackLanguage)
        XCTAssertEqual(editor.subtitleMode, "always")
        XCTAssertFalse(editor.serverUpgradeRequired)

        // Another profile's screen must not show this one's choice, nor take
        // the answer of a read that began for it.
        transport.failReadsOf = nil
        transport.effectiveDelay = .milliseconds(50)
        let stale = Task { @MainActor in await editor.load() }
        await Task.yield()
        editor.bindProfile(id: "other")
        XCTAssertEqual(editor.subtitleFallbackLanguage, PlaybackPrefSentinel.none)
        await stale.value
        XCTAssertFalse(editor.offersSubtitleFallbackLanguage)
        await editor.loadIfNeeded()
        XCTAssertTrue(editor.offersSubtitleFallbackLanguage)
        let reads = transport.effectiveCalls().count
        await editor.loadIfNeeded()
        XCTAssertEqual(transport.effectiveCalls().count, reads, "a loaded screen isn't read again")
    }

    // MARK: - Reads

    func testLoadAdoptsTheResolvedValues() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = [
            .init(key: SettingKey.playbackSubtitleLanguage.rawValue, value: .string("es"),
                  source: .scope(.profile), scope: .profile),
            .init(key: SettingKey.playbackSubtitleMode.rawValue, value: .string("off"),
                  source: .scope(.profile), scope: .profile),
            .init(key: SettingKey.playbackShowForcedSubtitles.rawValue, value: .bool(false),
                  source: .scope(.profile), scope: .profile),
            .init(key: SettingKey.catalogMetadataLanguage.rawValue, value: .string("it"),
                  source: .scope(.profile), scope: .profile),
        ]
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        await editor.load()

        XCTAssertEqual(editor.subtitleLanguage, "es")
        XCTAssertEqual(editor.subtitleMode, "off")
        // The contract's default is true: a stored false must not read as absent.
        XCTAssertEqual(editor.showForcedSubtitles, "off")
        XCTAssertEqual(editor.preferredMetadataLanguage, "it")
    }

    /// A null language is "no preference", which the editor shows as its
    /// sentinel rather than as a literal.
    func testANullLanguageBecomesTheNonePickerSentinel() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = [
            .init(key: SettingKey.playbackSubtitleLanguage.rawValue, value: .null,
                  source: .contractDefault),
            .init(key: SettingKey.catalogMetadataLanguage.rawValue, value: .null,
                  source: .contractDefault),
        ]
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        await editor.load()

        XCTAssertEqual(editor.subtitleLanguage, PlaybackPrefSentinel.none)
        XCTAssertEqual(editor.preferredMetadataLanguage, PlaybackPrefSentinel.none)
    }

    // MARK: - Server upgrade required

    /// A server with no canonical settings routes is a distinct, actionable
    /// state: the screens explain it instead of rendering a broken control.
    func testAnOldServerReadDisablesSubsequentProfileSaveAttempts() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.failReadsWith = .serverUpgradeRequired
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        await editor.load()
        XCTAssertTrue(editor.serverUpgradeRequired)
        await editor.setSubtitleLanguage("en")
        await editor.setPreferredMetadataLanguage("fr")

        XCTAssertTrue(transport.writes().isEmpty)
        XCTAssertEqual(editor.saveState, .serverUpgradeRequired)
    }

    func testAnOldServerSurfacesAsUpgradeRequiredOnWrite() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.failWritesWith = .serverUpgradeRequired
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        await editor.setSubtitleLanguage("en")

        XCTAssertEqual(editor.saveState, .serverUpgradeRequired)
        XCTAssertTrue(editor.serverUpgradeRequired)

        let attempts = transport.writes().count
        await editor.setSubtitleLanguage("fr")
        XCTAssertEqual(
            transport.writes().count,
            attempts,
            "once the old server is known, later edits must not issue broken requests"
        )
    }

    func testOldServerDetectionStopsAnOverlappingSubtitleSaveDrain() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.failWritesWith = .serverUpgradeRequired
        await transport.writeGate.block(.string("en"))
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        let firstSave = Task { @MainActor in await editor.setSubtitleLanguage("en") }
        await transport.writeGate.waitUntilEntered(.string("en"))

        await editor.setSubtitleLanguage("fr")
        await transport.writeGate.release(.string("en"))
        await firstSave.value

        XCTAssertEqual(transport.writes().map(\.value), [.string("en")])
        XCTAssertTrue(editor.serverUpgradeRequired)

        transport.failWritesWith = nil
        transport.effective = [
            .init(
                key: SettingKey.playbackSubtitleLanguage.rawValue,
                value: .string("ja"),
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        await editor.load()
        await editor.setSubtitleMode(SubtitleMode.always.rawValue)
        XCTAssertEqual(
            transport.writes().filter { $0.key == .playbackSubtitleLanguage }.map(\.value),
            [.string("en")],
            "a later successful load and sibling edit must not revive the obsolete queued edit"
        )
        XCTAssertEqual(editor.subtitleLanguage, "ja", "nothing is left queued, so the read repaints")
    }

    func testOldServerDetectionStopsAnOverlappingMetadataSaveDrain() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.failWritesWith = .serverUpgradeRequired
        await transport.writeGate.block(.string("en"))
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        let firstSave = Task { @MainActor in await editor.setPreferredMetadataLanguage("en") }
        await transport.writeGate.waitUntilEntered(.string("en"))

        await editor.setPreferredMetadataLanguage("fr")
        await transport.writeGate.release(.string("en"))
        await firstSave.value

        XCTAssertEqual(transport.writes().map(\.value), [.string("en")])
        XCTAssertTrue(editor.serverUpgradeRequired)

        transport.failWritesWith = nil
        transport.effective = [
            .init(
                key: SettingKey.catalogMetadataLanguage.rawValue,
                value: .string("ja"),
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        await editor.load()
        XCTAssertEqual(
            transport.writes().map(\.value),
            [.string("en")],
            "a later successful load must not revive the obsolete queued edit"
        )
        XCTAssertEqual(editor.preferredMetadataLanguage, "ja", "nothing is left queued, so the read repaints")
    }

    /// A transient read failure must not blank the screen: snapping every
    /// control to a contract default the profile never chose looks exactly like
    /// the server having wiped their settings.
    func testATransientReadFailureLeavesTheEditorAlone() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.setSubtitleLanguage("ko")
        await editor.setShowForcedSubtitles(false)

        transport.failReadsWith = .transport(description: "offline")
        await editor.load()

        XCTAssertEqual(editor.subtitleLanguage, "ko")
        XCTAssertEqual(editor.showForcedSubtitles, "off")
        XCTAssertFalse(editor.serverUpgradeRequired)
    }

    // MARK: - Bounded retry and held changes (owner decision D4)

    /// A write that may have been lost is retried as the same desired value
    /// within the bound, then held: not sent again until the user asks.
    func testATransientFailureIsRetriedWithinTheBoundThenHeld() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.seed(from: nil)

        transport.failWritesWith = .server(status: 503, code: nil, message: nil)
        await editor.setSubtitleMode(SubtitleMode.always.rawValue)

        var modeWrites = transport.writes().filter { $0.key == .playbackSubtitleMode }
        XCTAssertEqual(modeWrites.map(\.value), Array(repeating: .string("always"), count: 4),
                       "one attempt plus three bounded retries of the same value")
        XCTAssertEqual(editor.saveState, .held)
        XCTAssertTrue(editor.hasHeldChanges)

        // An edit of another control must not send the held value with it.
        transport.failWritesWith = nil
        await editor.setSubtitleLanguage("ja")
        XCTAssertEqual(transport.writesByKey()[.playbackSubtitleLanguage]?.value, .string("ja"))
        XCTAssertEqual(transport.writes().filter { $0.key == .playbackSubtitleMode }.count, 4)

        // "Try Again" sends it with a fresh budget.
        await editor.retryHeldChanges()
        modeWrites = transport.writes().filter { $0.key == .playbackSubtitleMode }
        XCTAssertEqual(modeWrites.count, 5)
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertFalse(editor.hasHeldChanges)
    }

    func testDiscardingAHeldChangeRepaintsTheServerValueWithoutWriting() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.seed(from: nil)
        transport.effective = [
            .init(
                key: SettingKey.playbackSubtitleLanguage.rawValue,
                value: .string("en"),
                source: .scope(.profile),
                scope: .profile
            ),
        ]

        transport.failWritesWith = .transport(description: "offline")
        await editor.setSubtitleLanguage("ja")
        XCTAssertTrue(editor.hasHeldChanges)

        // A reload while held keeps showing the user's unsaved choice.
        await editor.load()
        XCTAssertEqual(editor.subtitleLanguage, "ja")
        let attempts = transport.writes().count

        await editor.discardHeldChanges()
        XCTAssertFalse(editor.hasHeldChanges)
        XCTAssertEqual(editor.subtitleLanguage, "en", "discarding shows what the server holds")
        XCTAssertNil(editor.saveState)
        XCTAssertEqual(transport.writes().count, attempts, "discarding sends nothing")
    }

    func testFallbackLanguageIsUsableOnlyWhileAPreferredLanguageApplies() async {
        let transport = FakeProfileSettingsTransport()
        let fallback = EffectiveSettingValue(key: SettingKey.playbackSubtitleFallbackLanguage.rawValue, value: .string("en"),
                                             source: .scope(.profile), scope: .profile)
        // The preferred language can come from another scope.
        transport.effective = [fallback, .init(key: SettingKey.playbackSubtitleLanguage.rawValue, value: .string("nl"),
                                               source: .scope(.profileLibrary), scope: .profileLibrary)]
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        XCTAssertFalse(editor.usesSubtitleFallbackLanguage)
        await editor.load()
        XCTAssertTrue(editor.usesSubtitleFallbackLanguage)

        // Without one, the control stays and shows the stored fallback.
        transport.effective = [fallback]
        await editor.setSubtitleLanguage(PlaybackPrefSentinel.none)
        XCTAssertFalse(editor.usesSubtitleFallbackLanguage)
        XCTAssertTrue(editor.offersSubtitleFallbackLanguage)
        XCTAssertEqual(editor.subtitleFallbackLanguage, "en")
        XCTAssertEqual(transport.writes().map(\.key), [.playbackSubtitleLanguage])

        await editor.setSubtitleLanguage("de")
        XCTAssertTrue(editor.usesSubtitleFallbackLanguage)
        XCTAssertEqual(editor.subtitleFallbackLanguage, "en")
    }

    func testSubtitleLanguagesAreUsableOnlyWhileSubtitlesAreOn() async {
        let transport = FakeProfileSettingsTransport()
        func rows(mode: String) -> [EffectiveSettingValue] {
            [(SettingKey.playbackSubtitleLanguage, "nl", SettingScope.profile),
             (.playbackSubtitleFallbackLanguage, "en", .profile),
             // The behavior can come from another scope.
             (.playbackSubtitleMode, mode, .profileLibrary)].map { key, value, scope in
                .init(key: key.rawValue, value: .string(value), source: .scope(scope), scope: scope)
            }
        }
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        // The profile says Off, but which behavior applies can't be read.
        let off = UserProfile(id: "p", name: "P", avatarEmoji: nil, hasPin: false, isChild: false,
                              subtitleLanguage: "nl", subtitleMode: "off")
        editor.seed(from: off)
        transport.failReadsWith = .transport(description: "offline")
        await editor.load()
        XCTAssertEqual(editor.subtitleMode, "off")
        XCTAssertTrue(editor.usesSubtitleLanguage)

        // Another scope says Auto, and seeding again doesn't hide that.
        transport.failReadsWith = nil
        transport.effective = rows(mode: "auto")
        await editor.load()
        editor.seed(from: off)
        XCTAssertEqual(editor.subtitleMode, "auto")
        XCTAssertTrue(editor.usesSubtitleLanguage)

        transport.effective = rows(mode: "off")
        await editor.load()
        XCTAssertFalse(editor.usesSubtitleLanguage)
        XCTAssertFalse(editor.usesSubtitleFallbackLanguage)

        for mode in ["auto", "off", "always"] {
            transport.effective = rows(mode: mode)
            await editor.setSubtitleMode(mode)
            XCTAssertEqual(editor.usesSubtitleLanguage, mode != "off", mode)
            XCTAssertEqual(editor.usesSubtitleFallbackLanguage, mode != "off", mode)
            XCTAssertEqual(editor.subtitleLanguage, "nl", mode)
            XCTAssertEqual(editor.subtitleFallbackLanguage, "en", mode)
        }
        XCTAssertEqual(Set(transport.writes().map(\.key)), [.playbackSubtitleMode], "stored languages are never rewritten")
    }

    /// The profile held by the app can be older than a change saved here,
    /// whether or not the cleanup after the save has finished.
    func testReopeningWithoutAReadKeepsTheBehaviorSavedMeanwhile() async {
        let off = UserProfile(id: "p", name: "P", avatarEmoji: nil, hasPin: false, isChild: false,
                              subtitleLanguage: "nl", subtitleMode: "off")
        for cleanupFailure in [nil, SettingsAPIError.transport(description: "offline")] {
            let transport = FakeProfileSettingsTransport()
            transport.failReadsWith = .transport(description: "offline")
            transport.failDeviceDeletesWith = cleanupFailure
            let editor = ProfilePrefsEditor(writer: Self.writer(transport))
            editor.seed(from: off)
            await editor.load()
            await editor.setSubtitleMode("auto")
            editor.seed(from: off)
            await editor.load()
            XCTAssertEqual(editor.subtitleMode, "auto")
            XCTAssertTrue(editor.usesSubtitleLanguage)
            XCTAssertEqual(editor.subtitleLanguage, "nl")
        }
    }

    /// Two reads at once could show the older answer. Opening Subtitles on
    /// iPhone cancels the overview's read; elsewhere that one finishes.
    func testOpeningSubtitlesWaitsForTheReadAlreadyRunning() async {
        for cancelled in [false, true] {
            let transport = FakeProfileSettingsTransport()
            transport.failsCancelledReads = true
            transport.effective = Self.subtitleRows(language: .string("nl"), mode: "off")
            let editor = ProfilePrefsEditor(writer: Self.writer(transport))
            var overview: Task<Void, Never>?
            var subtitles: Task<Void, Never>?
            var readsMeanwhile = 0
            transport.duringNextRead = {
                // An answer only a second read gets.
                transport.effective = Self.subtitleRows(language: .string("nl"), mode: "auto")
                let reads = transport.effectiveCalls().count
                subtitles = Task { await editor.loadIfNeeded() }
                for _ in 0..<20 { await Task.yield() }
                readsMeanwhile = transport.effectiveCalls().count - reads
                if cancelled { overview?.cancel() }
            }
            overview = Task { await editor.load() }
            await overview?.value
            await subtitles?.value
            XCTAssertEqual(readsMeanwhile, 0)
            XCTAssertEqual(transport.effectiveCalls().filter { $0 == ProfileSettingKeys.all }.count, cancelled ? 2 : 1)
            XCTAssertEqual(editor.subtitleLanguage, "nl")
            XCTAssertEqual(editor.subtitleMode, cancelled ? "auto" : "off")
            XCTAssertEqual(editor.usesSubtitleLanguage, cancelled)
        }
    }

    /// Always on needs the language that applies, which the read already
    /// running is about to bring.
    func testAlwaysOnUsesTheReadAlreadyRunning() async {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .null, mode: "auto")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        var choice: Task<Bool, Never>?
        transport.duringNextRead = {
            choice = Task { await editor.chooseSubtitleMode(.always) }
            for _ in 0..<20 { await Task.yield() }
        }
        await editor.load()
        let asksForALanguage = await choice?.value
        XCTAssertEqual(asksForALanguage, true)
        XCTAssertEqual(transport.effectiveCalls().filter { $0 == ProfileSettingKeys.all }.count, 1)
    }

    func testAReadFromBeforeAProfileSwitchStaysOutWhenThatProfileReturns() async {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "off")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.bindProfile(id: "a")
        transport.duringNextRead = {
            editor.bindProfile(id: "b")
            editor.bindProfile(id: "a")
            transport.effective = Self.subtitleRows(language: .string("nl"), mode: "auto")
            await editor.load()
        }
        await editor.load()
        XCTAssertEqual(editor.subtitleLanguage, "nl")
        XCTAssertEqual(editor.subtitleMode, "auto")
    }

    /// Subtitles can also open before the overview gets to its own read.
    func testTheOverviewWaitsForTheReadSubtitlesStarted() async {
        let transport = FakeProfileSettingsTransport()
        transport.effective = Self.subtitleRows(language: .string("nl"), mode: "off")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        var overview: Task<Void, Never>?
        var readsMeanwhile = 0
        transport.duringNextRead = {
            transport.effective = Self.subtitleRows(language: .string("nl"), mode: "auto")
            let reads = transport.effectiveCalls().count
            overview = Task { await editor.load() }
            for _ in 0..<20 { await Task.yield() }
            readsMeanwhile = transport.effectiveCalls().count - reads
        }
        await editor.loadIfNeeded()
        await overview?.value
        XCTAssertEqual(readsMeanwhile, 0)
        XCTAssertEqual(editor.subtitleMode, "auto", "the newer answer stays")
        XCTAssertTrue(editor.usesSubtitleLanguage)
    }

    /// Reopening while the cleanup runs must not change what a refusal goes back to.
    func testReopeningDuringTheCleanupKeepsTheSavedBehaviorForARefusal() async {
        let transport = FakeProfileSettingsTransport()
        transport.failReadsWith = .transport(description: "offline")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        let off = UserProfile(id: "p", name: "P", avatarEmoji: nil, hasPin: false, isChild: false,
                              subtitleLanguage: "nl", subtitleMode: "off")
        editor.seed(from: off)
        await transport.deleteGate.block(.null)
        let save = Task { await editor.setSubtitleMode("auto") }
        await transport.deleteGate.waitUntilEntered(.null)
        editor.seed(from: off)
        await transport.deleteGate.release(.null)
        await save.value

        transport.failWritesWith = .invalidValue(message: "refused")
        await editor.setSubtitleMode("off")
        XCTAssertEqual(editor.subtitleMode, "auto")
        XCTAssertTrue(editor.usesSubtitleLanguage)
    }

    /// Reopening Settings seeds from the profile, which has no fallback
    /// language. Offline, a discard must still find the last value read.
    func testDiscardingAHeldFallbackLanguageOfflineAfterReopeningSettings() async {
        let transport = FakeProfileSettingsTransport()
        transport.effective = [.init(key: SettingKey.playbackSubtitleFallbackLanguage.rawValue, value: .string("en"),
                                     source: .scope(.profile), scope: .profile)]
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.failWritesWith = .transport(description: "offline")
        transport.failReadsWith = .transport(description: "offline")
        await editor.setSubtitleFallbackLanguage("fr")
        editor.seed(from: nil)
        XCTAssertEqual(editor.subtitleFallbackLanguage, "fr", "the held choice stays on screen")

        await editor.discardHeldChanges()

        XCTAssertEqual(editor.subtitleFallbackLanguage, "en")
    }

    /// Offline, the reload after a discard fails and leaves the fields alone.
    /// The discarded value must not stay on screen, and the next change to
    /// any other control must not send it along.
    func testDiscardingAHeldChangeOfflineDoesNotSendItWithTheNextEdit() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        transport.effective = [
            .init(
                key: SettingKey.playbackSubtitleLanguage.rawValue,
                value: .string("en"),
                source: .scope(.profile),
                scope: .profile
            ),
            .init(
                key: SettingKey.catalogMetadataLanguage.rawValue,
                value: .string("de"),
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        await editor.load()

        transport.failWritesWith = .transport(description: "offline")
        transport.failReadsWith = .transport(description: "offline")
        await editor.setSubtitleLanguage("ja")
        await editor.setPreferredMetadataLanguage("ko")
        XCTAssertTrue(editor.hasHeldChanges)
        let heldAttempts = transport.writes().count

        await editor.discardHeldChanges()
        XCTAssertFalse(editor.hasHeldChanges)
        XCTAssertEqual(editor.subtitleLanguage, "en", "the discarded control shows the last server value")
        XCTAssertEqual(editor.preferredMetadataLanguage, "de")

        transport.failWritesWith = nil
        await editor.setSubtitleMode(SubtitleMode.always.rawValue)

        let sent = transport.writes().dropFirst(heldAttempts)
        XCTAssertEqual(sent.map(\.key), [.playbackSubtitleMode], "only the new edit is sent")
        XCTAssertEqual(editor.saveState, .saved)
    }

    func testANewEditReplacesAHeldValue() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.seed(from: nil)

        transport.failWritesWith = .transport(description: "offline")
        await editor.setPreferredMetadataLanguage("ja")
        XCTAssertEqual(editor.saveState, .held)

        transport.failWritesWith = nil
        await editor.setPreferredMetadataLanguage("ko")

        let values = transport.writes().filter { $0.key == .catalogMetadataLanguage }.map(\.value)
        XCTAssertEqual(values.last, .string("ko"))
        XCTAssertFalse(values.dropLast().contains(.string("ko")))
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertFalse(editor.hasHeldChanges)
    }

    func testANewEditReplacesAHeldSubtitleValue() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.seed(from: nil)

        transport.failWritesWith = .server(status: 503, code: nil, message: nil)
        await editor.setSubtitleMode(SubtitleMode.always.rawValue)
        XCTAssertEqual(editor.saveState, .held)

        transport.failWritesWith = nil
        await editor.setSubtitleMode(SubtitleMode.off.rawValue)

        let values = transport.writes().filter { $0.key == .playbackSubtitleMode }.map(\.value)
        XCTAssertEqual(values.last, .string("off"))
        XCTAssertFalse(values.dropLast().contains(.string("off")))
        XCTAssertFalse(editor.hasHeldChanges)
        XCTAssertEqual(editor.saveState, .saved)
    }

    /// The writer records a hold after the final failed attempt without
    /// checking for a newer edit. An edit queued while that attempt was in
    /// flight must still replace the hold, or "Try Again" would later send
    /// the old value over it.
    func testAnEditQueuedDuringTheFinalAttemptReplacesTheHeldValue() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: ProfileSettingsWriter(
            transport: transport,
            retryPolicy: .init(maximumAutomaticRetries: 0, base: .milliseconds(1), maximum: .milliseconds(1))
        ))
        editor.seed(from: nil)
        await transport.writeGate.block(.string("always"))
        transport.setWriteFailure(.server(status: 503, code: nil, message: nil), for: .playbackSubtitleMode)

        let firstSave = Task { @MainActor in await editor.setSubtitleMode(SubtitleMode.always.rawValue) }
        await transport.writeGate.waitUntilEntered(.string("always"))
        // The fake captured the failure when "always" entered, so it still fails.
        transport.setWriteFailure(nil, for: .playbackSubtitleMode)
        await editor.setSubtitleMode(SubtitleMode.off.rawValue)
        await transport.writeGate.release(.string("always"))
        await firstSave.value

        XCTAssertEqual(
            transport.writes().filter { $0.key == .playbackSubtitleMode }.map(\.value),
            [.string("always"), .string("off")]
        )
        XCTAssertFalse(editor.hasHeldChanges)
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertEqual(editor.subtitleMode, "off")
    }

    /// The same race, seen by a reload: while a sibling write in the same
    /// pass is in flight, the stale hold and the newer edit both exist. A
    /// reload then must keep showing the newer edit, or it lands while the
    /// control shows the held value.
    func testAReloadBeforeAStaleHoldIsReplacedKeepsTheNewerEdit() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = [
            .init(key: SettingKey.playbackSubtitleLanguage.rawValue, value: .string("ja"),
                  source: .scope(.profile), scope: .profile),
        ]
        let editor = ProfilePrefsEditor(writer: ProfileSettingsWriter(
            transport: transport,
            retryPolicy: .init(maximumAutomaticRetries: 0, base: .milliseconds(1), maximum: .milliseconds(1))
        ))
        editor.seed(from: nil)
        await transport.writeGate.block(.string("ja"))
        await transport.writeGate.block(.string("always"))
        await transport.writeGate.block(.bool(false))

        // Queue mode and forced behind a language write so one pass sends both.
        let languageEdit = Task { @MainActor in await editor.setSubtitleLanguage("ja") }
        await transport.writeGate.waitUntilEntered(.string("ja"))
        await editor.setSubtitleMode(SubtitleMode.always.rawValue)
        await editor.setShowForcedSubtitles(false)
        transport.setWriteFailure(.server(status: 503, code: nil, message: nil), for: .playbackSubtitleMode)
        await transport.writeGate.release(.string("ja"))

        // The mode's only attempt is in flight when the user moves the control.
        await transport.writeGate.waitUntilEntered(.string("always"))
        transport.setWriteFailure(nil, for: .playbackSubtitleMode)
        await editor.setSubtitleMode(SubtitleMode.off.rawValue)
        await transport.writeGate.release(.string("always"))

        // "always" is held, "off" is queued, and the forced write is in flight.
        await transport.writeGate.waitUntilEntered(.bool(false))
        await editor.load()
        XCTAssertEqual(editor.subtitleMode, "off", "a reload must not show a stale hold over a newer edit")
        await transport.writeGate.release(.bool(false))
        await languageEdit.value

        XCTAssertEqual(
            transport.writes().filter { $0.key == .playbackSubtitleMode }.map(\.value),
            [.string("always"), .string("off")]
        )
        XCTAssertEqual(editor.subtitleMode, "off")
        XCTAssertFalse(editor.hasHeldChanges)
        XCTAssertEqual(editor.saveState, .saved)
    }

    /// A refusal retrying cannot change is reported, not retried.
    func testRefusedMetadataLanguageRestoresTheConfirmedSelection() async {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.seed(from: nil)
        transport.failWritesWith = .invalidValue(message: "refused")
        await editor.setPreferredMetadataLanguage("fr")
        XCTAssertEqual(editor.preferredMetadataLanguage, PlaybackPrefSentinel.none)
        guard case .failed = editor.saveState else { return XCTFail("Expected failure") }
    }

    func testARefusedWriteIsNotRetried() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.failWritesWith = .invalidValue(message: "not a language tag")
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.seed(from: nil)

        await editor.setSubtitleLanguage("not a tag")

        XCTAssertEqual(transport.writes().count, 1)
        guard case .failed(let message) = editor.saveState else {
            return XCTFail("expected a failed save, got \(String(describing: editor.saveState))")
        }
        XCTAssertEqual(AppLanguage.string(message), "not a language tag")
        XCTAssertFalse(editor.hasHeldChanges)
    }

    /// A value the server refused is released: the control goes back to the
    /// server value, and the next edit of a sibling control does not send the
    /// refused value again.
    func testARefusedSubtitleWriteIsNotSentAgainWithTheNextEdit() async throws {
        let refusals: [SettingsAPIError] = [
            .invalidValue(message: "not a language tag"),
            .server(status: 403, code: "forbidden", message: nil),
        ]
        for refusal in refusals {
            let transport = FakeProfileSettingsTransport()
            transport.failWritesByKey[.playbackSubtitleLanguage] = refusal
            let editor = ProfilePrefsEditor(writer: Self.writer(transport))
            editor.seed(from: nil)

            await editor.setSubtitleLanguage("not a tag")
            guard case .failed = editor.saveState else {
                return XCTFail("the refusal must be reported: \(refusal)")
            }
            XCTAssertEqual(editor.subtitleLanguage, PlaybackPrefSentinel.none, "\(refusal)")

            await editor.setSubtitleMode(SubtitleMode.always.rawValue)

            XCTAssertEqual(
                transport.writes().filter { $0.key == .playbackSubtitleLanguage }.count,
                1,
                "a refused value is not re-sent: \(refusal)"
            )
            XCTAssertEqual(
                transport.writes().filter { $0.key == .playbackSubtitleMode }.map(\.value),
                [.string("always")]
            )
            XCTAssertEqual(editor.saveState, .saved)
        }
    }

    func testEachEditProducesItsOwnWrite() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        await editor.setSubtitleMode(SubtitleMode.always.rawValue)
        await editor.setSubtitleMode(SubtitleMode.off.rawValue)

        let modeWrites = transport.writes().filter { $0.key == .playbackSubtitleMode }
        XCTAssertEqual(modeWrites.map(\.value), [.string("always"), .string("off")])
    }

    func testQueuedSubtitleEditsKeepTheProfileThatOwnedEachEdit() async throws {
        let transport = FakeProfileSettingsTransport()
        await transport.writeGate.block(.string("ja"))
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.bindProfile(id: "profile-1")
        editor.seed(from: nil)

        let firstSave = Task { @MainActor in await editor.setSubtitleLanguage("ja") }
        await transport.writeGate.waitUntilEntered(.string("ja"))

        editor.bindProfile(id: "profile-2")
        await editor.setSubtitleLanguage("ko")
        await transport.writeGate.release(.string("ja"))
        await firstSave.value

        let writes = transport.writes().filter { $0.key == .playbackSubtitleLanguage }
        XCTAssertEqual(writes.map(\.value), [.string("ja"), .string("ko")])
        XCTAssertEqual(writes.map(\.profileId), ["profile-1", "profile-2"])
    }

    func testFailedWriteForPreviousProfileSurvivesAQueuedCurrentProfileEdit() async throws {
        let transport = FakeProfileSettingsTransport()
        await transport.writeGate.block(.string("ja"))
        transport.setWriteFailure(
            .transport(description: "response lost"),
            for: .playbackSubtitleLanguage
        )
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.bindProfile(id: "profile-1")
        editor.seed(from: nil)

        let firstSave = Task { @MainActor in await editor.setSubtitleLanguage("ja") }
        await transport.writeGate.waitUntilEntered(.string("ja"))

        editor.bindProfile(id: "profile-2")
        await editor.setSubtitleLanguage("ko")
        transport.setWriteFailure(nil, for: .playbackSubtitleLanguage)
        await transport.writeGate.release(.string("ja"))
        await firstSave.value

        let writes = transport.writes().filter { $0.key == .playbackSubtitleLanguage }
        XCTAssertEqual(writes.map(\.value), [.string("ja"), .string("ja"), .string("ko")])
        XCTAssertEqual(
            writes.map(\.profileId),
            ["profile-1", "profile-1", "profile-2"],
            "the previous profile's ambiguous write is retried for that profile before the new edit"
        )
    }

    func testQueuedMetadataEditsKeepTheProfileThatOwnedEachEdit() async throws {
        let transport = FakeProfileSettingsTransport()
        await transport.writeGate.block(.string("ja"))
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.bindProfile(id: "profile-1")
        editor.seed(from: nil)

        let firstSave = Task { @MainActor in await editor.setPreferredMetadataLanguage("ja") }
        await transport.writeGate.waitUntilEntered(.string("ja"))

        editor.bindProfile(id: "profile-2")
        await editor.setPreferredMetadataLanguage("ko")
        await transport.writeGate.release(.string("ja"))
        await firstSave.value

        let writes = transport.writes().filter { $0.key == .catalogMetadataLanguage }
        XCTAssertEqual(writes.map(\.value), [.string("ja"), .string("ko")])
        XCTAssertEqual(writes.map(\.profileId), ["profile-1", "profile-2"])
    }

    func testProfileSwitchSettlesMetadataSaveStateWithoutAReplacementWrite() async throws {
        let outcomes: [SettingsAPIError?] = [
            nil,
            .transport(description: "response lost"),
        ]

        for outcome in outcomes {
            let transport = FakeProfileSettingsTransport()
            await transport.writeGate.block(.string("ja"))
            transport.failWritesWith = outcome
            let editor = ProfilePrefsEditor(writer: Self.writer(transport))
            editor.bindProfile(id: "profile-1")
            editor.seed(from: nil)

            let save = Task { @MainActor in await editor.setPreferredMetadataLanguage("ja") }
            await transport.writeGate.waitUntilEntered(.string("ja"))

            editor.bindProfile(id: "profile-2")
            await transport.writeGate.release(.string("ja"))
            await save.value

            XCTAssertNil(
                editor.saveState,
                "a stale completion must not leave the newly bound profile showing Saving"
            )
        }
    }

    // MARK: - Reads never send

    /// A value the effective read resolved from a *narrower* scope must not be
    /// written back at `profile` scope on screen open.
    ///
    /// All three subtitle keys list `profile_device` in `allowed_scopes`, and
    /// the web admin's per-device settings pane writes them there. This editor
    /// only ever writes at `profile`, so sending a value the read painted
    /// would promote one device's override to the whole household, with the
    /// user having touched nothing.
    func testOpeningTheScreenDoesNotPromoteADeviceOverrideToTheProfile() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        // The profile's own language is "ja"; this device has a profile_device
        // row of "en", which is what the effective endpoint resolves.
        editor.seed(from: nil)
        transport.effective = [
            .init(
                key: SettingKey.playbackSubtitleLanguage.rawValue,
                value: .string("en"),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            .init(
                key: SettingKey.playbackSubtitleMode.rawValue,
                value: .string(SubtitleMode.always.rawValue),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            .init(
                key: SettingKey.playbackShowForcedSubtitles.rawValue,
                value: .bool(false),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
        ]
        await editor.load()
        XCTAssertEqual(editor.subtitleLanguage, "en", "precondition: the resolved value is painted")
        XCTAssertTrue(
            transport.writes().isEmpty,
            "a repaint is not a user edit: writing it back would promote the device row to the profile"
        )

        await editor.setSubtitleMode(SubtitleMode.off.rawValue)

        XCTAssertEqual(
            transport.writes().map(\.key),
            [.playbackSubtitleMode],
            "an edit sends only the control the user changed"
        )
    }

    /// A reload that lands while the user's write is in flight is a read,
    /// not an edit. Sending it back would revert the user's choice on the
    /// server.
    func testAReloadDuringASubtitleWriteKeepsTheUserValueOnScreen() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.seed(from: nil)
        transport.effective = [
            .init(key: SettingKey.playbackSubtitleLanguage.rawValue, value: .string("en"),
                  source: .scope(.profile), scope: .profile),
        ]
        await transport.writeGate.block(.string("ja"))

        let edit = Task { @MainActor in await editor.setSubtitleLanguage("ja") }
        await transport.writeGate.waitUntilEntered(.string("ja"))
        await editor.load()
        XCTAssertEqual(editor.subtitleLanguage, "ja", "a read must not replace an edit still in flight")
        await transport.writeGate.release(.string("ja"))
        await edit.value

        XCTAssertEqual(editor.subtitleLanguage, "ja")
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertEqual(transport.writes().filter { $0.key == .playbackSubtitleLanguage }.count, 1)
    }

    func testAReloadDuringAMetadataWriteKeepsTheEditOnScreen() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.seed(from: nil)
        await transport.writeGate.block(.string("ja"))

        let edit = Task { @MainActor in await editor.setPreferredMetadataLanguage("ja") }
        await transport.writeGate.waitUntilEntered(.string("ja"))
        transport.effective = [
            .init(key: SettingKey.catalogMetadataLanguage.rawValue, value: .string("de"),
                  source: .scope(.profile), scope: .profile),
        ]
        await editor.load()
        await transport.writeGate.release(.string("ja"))
        await edit.value

        XCTAssertEqual(
            transport.writes().filter { $0.key == .catalogMetadataLanguage }.map(\.value),
            [.string("ja")]
        )
        XCTAssertEqual(editor.preferredMetadataLanguage, "ja")
        XCTAssertEqual(editor.saveState, .saved)
    }

    /// A write that was not sent because a precondition failed is still owed,
    /// so the next edit must send it too rather than treat the field as
    /// already persisted.
    func testAnUnsentWriteIsSentWithTheNextEdit() async throws {
        let transport = FakeProfileSettingsTransport()
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        editor.seed(from: nil)
        transport.failWritesWith = .profileRequired
        await editor.setSubtitleLanguage("ko")
        XCTAssertEqual(transport.writes().filter { $0.key == .playbackSubtitleLanguage }.count, 1)

        transport.failWritesWith = nil
        await editor.setSubtitleMode(SubtitleMode.always.rawValue)

        let languageWrites = transport.writes().filter { $0.key == .playbackSubtitleLanguage }
        XCTAssertEqual(languageWrites.count, 2,
                       "a failed write must stay owed rather than being marked persisted")
        XCTAssertEqual(languageWrites.last?.value, .string("ko"))
        XCTAssertEqual(transport.writesByKey()[.playbackSubtitleMode]?.value, .string("always"))
    }

    func testOverlappingEditsToOneProfileKeyLandNewestLast() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.writeDelays[.string("ja")] = .milliseconds(100)
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))

        let firstSave = Task { @MainActor in await editor.setSubtitleLanguage("ja") }
        try await waitUntil("the first language write to start") {
            transport.writes().count == 1
        }

        await editor.setSubtitleLanguage("ko")
        await firstSave.value

        let completedLanguages = transport.completedWrites()
            .filter { $0.key == .playbackSubtitleLanguage }
            .map(\.value)
        XCTAssertEqual(
            completedLanguages,
            [.string("ja"), .string("ko")],
            "same-key saves must serialize so an older slow PUT cannot overwrite the newer choice"
        )
        XCTAssertEqual(editor.subtitleLanguage, "ko")
        XCTAssertEqual(editor.saveState, .saved)
    }

    func testSubtitleRevertIsSentAfterTheSupersededWriteFailsAmbiguously() async throws {
        let transport = FakeProfileSettingsTransport()
        await transport.writeGate.block(.string("ja"))
        transport.setWriteFailure(
            .transport(description: "response lost"),
            for: .playbackSubtitleLanguage
        )
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.seed(from: nil)

        let firstSave = Task { @MainActor in await editor.setSubtitleLanguage("ja") }
        try await waitUntil("the first subtitle-language write to start") {
            transport.writes().count == 1
        }

        // The first request may have reached the server even though its
        // response was lost. Going back to the server value still owes an
        // explicit compensating write.
        transport.setWriteFailure(nil, for: .playbackSubtitleLanguage)
        await editor.setSubtitleLanguage(PlaybackPrefSentinel.none)
        await transport.writeGate.release(.string("ja"))
        await firstSave.value

        let values = transport.writes()
            .filter { $0.key == .playbackSubtitleLanguage }
            .map(\.value)
        XCTAssertEqual(
            values,
            [.string("ja"), .null],
            "an ambiguous failure must not suppress the queued revert"
        )
        XCTAssertEqual(editor.subtitleLanguage, PlaybackPrefSentinel.none)
        XCTAssertEqual(editor.saveState, .saved)
    }

    func testSuccessfulLanguageWriteUpdatesThePreferenceStoreWhenASiblingFails() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.failWritesByKey[.playbackSubtitleMode] = .server(
            status: 403,
            code: "forbidden",
            message: nil
        )
        await transport.writeGate.block(.string("ja"))
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        ProfilePrefsStore.shared.clear()
        defer { ProfilePrefsStore.shared.clear() }

        // Both edits go out in one drain: the mode edit queues behind the
        // language write.
        let languageEdit = Task { @MainActor in await editor.setSubtitleLanguage("ja") }
        await transport.writeGate.waitUntilEntered(.string("ja"))
        await editor.setSubtitleMode(SubtitleMode.always.rawValue)
        await transport.writeGate.release(.string("ja"))
        await languageEdit.value

        XCTAssertEqual(
            ProfilePrefsStore.shared.preferredSubtitleLanguage,
            "ja",
            "a landed language row must update local ordering even when another row in the drain fails"
        )
        guard case .failed = editor.saveState else {
            return XCTFail("the sibling failure must still be reported")
        }
    }

    func testAProfileWriteReResolvesWhenADeviceOverrideStillWins() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.failDeviceDeletesWith = .transport(description: "offline")
        transport.effective = [
            .init(
                key: SettingKey.playbackSubtitleLanguage.rawValue,
                value: .string("en"),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
        ]
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()

        await editor.setSubtitleLanguage("ja")

        XCTAssertEqual(
            transport.deviceDeletes(),
            [.playbackSubtitleLanguage],
            "a subtitle track profile write must first attempt to clear any stale profile_device override"
        )
        XCTAssertEqual(
            transport.effectiveCalls().filter { $0 == ProfileSettingKeys.all }.count,
            2,
            "when clearing the shadowing override fails, a profile write must refresh the shadowed effective value"
        )
        XCTAssertEqual(
            editor.subtitleLanguage,
            "en",
            "the editor must show the still-winning device override, not the ineffective optimistic profile value"
        )
        XCTAssertTrue(
            editor.subtitleProfileOverrideMessage.map { AppLanguage.string($0) }?.contains("This device, for this profile") == true,
            "the UI needs a visible explanation for why the saved profile value did not become effective"
        )
    }

    func testEditDuringShadowRefreshStillSavesNewestValue() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.failDeviceDeletesWith = .transport(description: "offline")
        transport.effective = [
            .init(
                key: SettingKey.playbackSubtitleLanguage.rawValue,
                value: .string("en"),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
        ]
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        await editor.load()
        transport.effectiveDelay = .milliseconds(100)

        let firstSave = Task { @MainActor in await editor.setSubtitleLanguage("ja") }
        for _ in 0..<100 {
            if transport.effectiveCalls().filter({ $0 == ProfileSettingKeys.all }).count >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(transport.effectiveCalls().filter { $0 == ProfileSettingKeys.all }.count, 2, "the post-write resolution read must start")

        await editor.setSubtitleLanguage("ko")
        await firstSave.value

        let languages = transport.writes()
            .filter { $0.key == .playbackSubtitleLanguage }
            .map(\.value)
        XCTAssertEqual(
            languages,
            [.string("ja"), .string("ko")],
            "an edit queued while the shadow-resolution read is suspended must get its own serialized write"
        )
        XCTAssertEqual(
            editor.subtitleLanguage,
            "en",
            "the device override remains the displayed effective value after the profile write lands"
        )
        XCTAssertEqual(editor.saveState, .held)
        transport.failDeviceDeletesWith = nil
        transport.effective = [.init(
            key: SettingKey.playbackSubtitleLanguage.rawValue, value: .string("ko"),
            source: .scope(.profile), scope: .profile
        )]
        await editor.retryHeldChanges()
        XCTAssertEqual(editor.subtitleLanguage, "ko")
        XCTAssertFalse(editor.hasHeldChanges)
        XCTAssertEqual(transport.writes().count, 2, "Retry only the unfinished cleanup")
    }

    func testFailedSubtitleClearFollowsItsProfileAcrossRebinding() async {
        let transport = FakeProfileSettingsTransport()
        transport.failDeviceDeletesWith = .transport(description: "offline")
        await transport.deleteGate.block(.null)
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.bindProfile(id: "a")
        let save = Task { @MainActor in await editor.setSubtitleLanguage("ja") }
        await transport.deleteGate.waitUntilEntered(.null)
        editor.bindProfile(id: "b")
        await transport.deleteGate.release(.null)
        await save.value
        XCTAssertFalse(editor.hasHeldChanges)
        editor.bindProfile(id: "a")
        XCTAssertTrue(editor.hasHeldChanges)
        transport.failDeviceDeletesWith = nil
        await editor.retryHeldChanges()
        XCTAssertFalse(editor.hasHeldChanges)
        XCTAssertEqual(transport.deviceDeletes().count, 2)
        XCTAssertEqual(transport.writes().count, 1)
    }

    func testMetadataEditRevertedDuringWriteStillLandsNewestValue() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.writeDelays[.string("ja")] = .milliseconds(100)
        let editor = ProfilePrefsEditor(writer: Self.writer(transport))
        editor.seed(from: nil)

        let firstSave = Task { @MainActor in await editor.setPreferredMetadataLanguage("ja") }
        try await waitUntil("the first metadata-language write to start") {
            transport.writes().count == 1
        }

        await editor.setPreferredMetadataLanguage(PlaybackPrefSentinel.none)
        await firstSave.value

        let values = transport.writes()
            .filter { $0.key == .catalogMetadataLanguage }
            .map(\.value)
        XCTAssertEqual(
            values,
            [.string("ja"), .null],
            "going back to the server value while an older PUT is suspended must enqueue the revert"
        )
        XCTAssertEqual(editor.preferredMetadataLanguage, PlaybackPrefSentinel.none)
        XCTAssertEqual(editor.saveState, .saved)
    }

    /// A writer whose bounded retries run without real delays.
    private static func writer(_ transport: ProfileSettingsTransport) -> ProfileSettingsWriter {
        ProfileSettingsWriter(
            transport: transport,
            retryPolicy: .init(maximumAutomaticRetries: 3, base: .milliseconds(1), maximum: .milliseconds(1))
        )
    }
}

// MARK: - Fakes

/// A ``ProfileSettingsTransport`` that records what it was asked to do and can
/// be told to fail the way the real API fails.
final class FakeProfileSettingsTransport: ProfileSettingsTransport, @unchecked Sendable {
    struct Write: Equatable {
        let key: SettingKey
        let value: SettingJSONValue
        let profileId: String?
    }

    var effective: [EffectiveSettingValue] = []
    var revision = SettingKey.revision
    var failReadsWith: SettingsAPIError?
    var failReadsOf: SettingKey?
    var failWritesWith: SettingsAPIError?
    var failAlwaysOnWith: SettingsAPIError?
    var duringAlwaysOn: (@MainActor () async -> Void)?
    var duringNextRead: (@MainActor () async -> Void)?
    var failDeviceDeletesWith: SettingsAPIError?
    var failWritesByKey: [SettingKey: SettingsAPIError] = [:]
    var writeDelays: [SettingJSONValue: Duration] = [:]
    var effectiveDelay: Duration?
    var failsCancelledReads = false
    let writeGate = ProfileSettingsWriteGate()
    let deleteGate = ProfileSettingsWriteGate()

    private let lock = NSLock()
    private var recordedWrites: [Write] = []
    private var recordedCompletions: [Write] = []
    private var recordedEffectiveCalls: [[SettingKey]] = []
    private var recordedDeviceDeletes: [SettingKey] = []
    private var recordedAlwaysOnLanguages: [String] = []

    func alwaysOnLanguages() -> [String] { lock.withLock { recordedAlwaysOnLanguages } }

    func putAlwaysOnSubtitles(language: String, profileId: String?, requestIdentity: HTTPRequestIdentity?) async throws {
        lock.withLock { recordedAlwaysOnLanguages.append(language) }
        await duringAlwaysOn?()
        if let failAlwaysOnWith { throw failAlwaysOnWith }
    }

    func deviceDeletes() -> [SettingKey] {
        lock.lock()
        defer { lock.unlock() }
        return recordedDeviceDeletes
    }

    func writes() -> [Write] {
        lock.lock()
        defer { lock.unlock() }
        return recordedWrites
    }

    /// The last write per key, which is what a caller asserting "what did this
    /// setter send" wants.
    func writesByKey() -> [SettingKey: Write] {
        var byKey: [SettingKey: Write] = [:]
        for write in writes() {
            byKey[write.key] = write
        }
        return byKey
    }

    func effectiveCalls() -> [[SettingKey]] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEffectiveCalls
    }

    func completedWrites() -> [Write] {
        lock.lock()
        defer { lock.unlock() }
        return recordedCompletions
    }

    func setWriteFailure(_ error: SettingsAPIError?, for key: SettingKey) {
        lock.lock()
        failWritesByKey[key] = error
        lock.unlock()
    }

    // MARK: ProfileSettingsTransport

    func effectiveValues(keys: [SettingKey]) async throws -> EffectiveSettingValuesResponse {
        let (settings, failure, delay) = lock.withLock {
            recordedEffectiveCalls.append(keys)
            return (effective, failReadsWith, effectiveDelay)
        }
        let during = duringNextRead
        duringNextRead = nil
        await during?()
        if failsCancelledReads { try Task.checkCancellation() }
        if let delay { try? await Task.sleep(for: delay) }
        if let failure { throw failure }
        if let failReadsOf, keys.contains(failReadsOf) { throw SettingsAPIError.transport(description: "offline") }
        // Only what was asked for, as the server answers.
        let asked = Set(keys.map(\.rawValue))
        return EffectiveSettingValuesResponse(settings: settings.filter { asked.contains($0.key) }, revision: revision)
    }

    func putValue(key: SettingKey, value: SettingJSONValue, profileId: String?) async throws {
        let write = Write(key: key, value: value, profileId: profileId)
        let (failure, delay) = lock.withLock {
            recordedWrites.append(write)
            return (failWritesByKey[key] ?? failWritesWith, writeDelays[value])
        }
        await writeGate.waitIfBlocked(value)
        if let delay { try? await Task.sleep(for: delay) }
        if let failure { throw failure }
        lock.withLock { recordedCompletions.append(write) }
    }

    func deleteDeviceValue(
        key: SettingKey,
        profileId: String?,
        requestIdentity: HTTPRequestIdentity?
    ) async throws {
        let failure = lock.withLock {
            recordedDeviceDeletes.append(key)
            return failDeviceDeletesWith
        }
        await deleteGate.waitIfBlocked(.null)
        if let failure { throw failure }
    }
}

actor ProfileSettingsWriteGate {
    private var blockedValues: Set<SettingJSONValue> = []
    private var waiters: [SettingJSONValue: [CheckedContinuation<Void, Never>]] = [:]
    private var enteredValues: Set<SettingJSONValue> = []
    private var entryWaiters: [SettingJSONValue: [CheckedContinuation<Void, Never>]] = [:]

    func block(_ value: SettingJSONValue) {
        blockedValues.insert(value)
    }

    func waitIfBlocked(_ value: SettingJSONValue) async {
        enteredValues.insert(value)
        let observers = entryWaiters.removeValue(forKey: value) ?? []
        for observer in observers {
            observer.resume()
        }
        guard blockedValues.contains(value) else { return }
        await withCheckedContinuation { continuation in
            waiters[value, default: []].append(continuation)
        }
    }

    func waitUntilEntered(_ value: SettingJSONValue) async {
        guard !enteredValues.contains(value) else { return }
        await withCheckedContinuation { continuation in
            entryWaiters[value, default: []].append(continuation)
        }
    }

    func release(_ value: SettingJSONValue) {
        blockedValues.remove(value)
        let resumptions = waiters.removeValue(forKey: value) ?? []
        for continuation in resumptions {
            continuation.resume()
        }
    }
}
