import XCTest
@testable import Silo

@MainActor
final class SettingsRedesignTests: XCTestCase {

    // MARK: - Scoped Playback Reset

    func testScopedPlaybackResetPreservesSubtitlesBrightnessSyncSpeedGravityOrientationAndHardware() async throws {
        let harness = try PlayerSettingsHarness()
        var customAppearance = SubtitleAppearance.default
        customAppearance.fontSize = .xxlarge
        customAppearance.fontColor = "#facc15"
        let customBrightness = SubtitleBrightness(sdr: 75, hdr: 55, dolbyVision: 45)

        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackPreferredQuality.rawValue,
                value: .string("720p"),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            EffectiveSettingValue(
                key: SettingKey.playbackAutoSkipRecap.rawValue,
                value: .bool(true),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleAppearance.rawValue,
                value: try SettingJSONValue.encoding(customAppearance),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleBrightness.rawValue,
                value: try SettingJSONValue.encoding(customBrightness),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            EffectiveSettingValue(
                key: SettingKey.playerSubtitleSyncMs.rawValue,
                value: .int(-350),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            EffectiveSettingValue(
                key: SettingKey.playerPlaybackSpeed.rawValue,
                value: .double(1.5),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            EffectiveSettingValue(
                key: SettingKey.playerVideoGravity.rawValue,
                value: .string("stretch"),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            EffectiveSettingValue(
                key: SettingKey.playerOrientationMode.rawValue,
                value: .string("rotateFreely"),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            EffectiveSettingValue(
                key: SettingKey.playerHdrEnabled.rawValue,
                value: .bool(false),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            EffectiveSettingValue(
                key: SettingKey.playerDolbyVisionEnabled.rawValue,
                value: .bool(false),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            EffectiveSettingValue(
                key: SettingKey.playerSeekCacheEnabled.rawValue,
                value: .bool(false),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
        ]
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.hasPlaybackDeviceOverrides)

        // After playback deletes succeed, the server still returns the untouched
        // subtitle, sync, speed, gravity, orientation, and hardware rows.
        let preservedRows = harness.transport.effective.filter { row in
            guard let key = SettingKey(rawValue: row.key) else { return false }
            return !SettingKey.playbackResetKeys.contains(key)
                && !SettingKey.playerCellularQualitySettings.contains(key)
        }
        harness.transport.reset()
        harness.transport.effective = preservedRows

        await harness.settings.resetPlaybackDeviceOverrides()

        let deletedKeys = Set(harness.transport.deletes())
        let expectedPlaybackKeys = Set(
            SettingKey.playbackResetKeys
                + (PlayerSettings.offersCellularQuality ? SettingKey.playerCellularQualitySettings : [])
        )
        XCTAssertEqual(deletedKeys, expectedPlaybackKeys)

        let forbiddenKeys: [SettingKey] = [
            .playbackSubtitleAppearance,
            .playbackSubtitleBrightness,
            .playerSubtitleSyncMs,
            .playerPlaybackSpeed,
            .playerVideoGravity,
            .playerOrientationMode,
            .playerHdrEnabled,
            .playerDolbyVisionEnabled,
            .playerSeekCacheEnabled,
        ]
        for key in forbiddenKeys {
            XCTAssertFalse(deletedKeys.contains(key), "Playback reset must never delete \(key.rawValue)")
        }

        XCTAssertFalse(harness.settings.hasPlaybackDeviceOverrides)
        XCTAssertEqual(harness.settings.preferredQualityResolution, "auto")
        XCTAssertFalse(harness.settings.autoSkipRecap)
        XCTAssertTrue(harness.settings.subtitleUsesDeviceAppearanceOverride)
        XCTAssertTrue(harness.settings.subtitleUsesDeviceBrightnessOverride)
        XCTAssertEqual(harness.settings.subtitleAppearance.fontSize, .xxlarge)
        XCTAssertEqual(harness.settings.subtitleBrightness, customBrightness)
        XCTAssertEqual(harness.settings.subtitleSyncMs, -350)
        XCTAssertEqual(harness.settings.playbackSpeed, 1.5)
        XCTAssertEqual(harness.settings.videoGravity, .stretch)
        XCTAssertEqual(harness.settings.playerOrientationMode, .rotateFreely)
        XCTAssertFalse(harness.settings.hdrEnabled)
        XCTAssertFalse(harness.settings.dolbyVisionEnabled)
    }

    // MARK: - Theme Music Single-Control Dual-Key Write

    func testThemeMusicSetModeWritesBothKeysInOrderForOffOnceAndLoop() async {
        let transport = FakeThemeMusicTransport()
        let identity = HTTPRequestIdentity(
            serverId: "server-1",
            serverURL: "https://silo.example",
            profileId: "profile-a",
            clientFamily: "mobile"
        )
        let store = ThemeMusicPreferences(transport: transport, requestIdentity: { identity })
        await store.refresh()

        store.setMode(.once)
        XCTAssertEqual(store.mode, .once)
        await store.waitForPendingWrites()
        XCTAssertEqual(transport.writes.map(\.key), [.uiThemeMusicEnabled, .uiThemeMusicLoop])
        XCTAssertEqual(transport.writes.map(\.scope), [.profileDevice, .profileDevice])
        XCTAssertEqual(transport.writes.map(\.value), [true, false])

        let beforeLoop = transport.writes.count
        store.setMode(.loop)
        XCTAssertEqual(store.mode, .loop)
        await store.waitForPendingWrites()
        let loopWrites = Array(transport.writes.dropFirst(beforeLoop))
        XCTAssertEqual(loopWrites.map(\.key), [.uiThemeMusicEnabled, .uiThemeMusicLoop])
        XCTAssertEqual(loopWrites.map(\.scope), [.profileDevice, .profileDevice])
        XCTAssertEqual(loopWrites.map(\.value), [true, true])

        let beforeOff = transport.writes.count
        store.setMode(.off)
        XCTAssertEqual(store.mode, .off)
        await store.waitForPendingWrites()
        let offWrites = Array(transport.writes.dropFirst(beforeOff))
        XCTAssertEqual(offWrites.map(\.key), [.uiThemeMusicEnabled, .uiThemeMusicLoop])
        XCTAssertEqual(offWrites.map(\.scope), [.profileDevice, .profileDevice])
        XCTAssertEqual(offWrites.map(\.value), [false, false])
    }

    // MARK: - Buffer Ahead Migration from Seek Cache

    func testLegacySeekCacheOffMigratesToMinimalFourSegmentsAndClearingRestoresAutomatic() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playerSeekCacheEnabled.rawValue,
                value: .bool(false),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
        ]

        await harness.settings.refreshFromServer()

        XCTAssertEqual(harness.settings.bufferAhead, .minimal)
        XCTAssertEqual(harness.settings.effectiveForwardBufferSegments, 4)

        // Explicit choice away from `.minimal` clears legacy `seekCacheEnabled == false`
        // so `.automatic` doesn't remain stuck at 4 segments.
        harness.settings.setBufferAhead(.automatic)
        XCTAssertEqual(harness.settings.bufferAhead, .automatic)
        XCTAssertTrue(harness.settings.seekCacheEnabled)
        XCTAssertEqual(harness.settings.effectiveForwardBufferSegments, 45)

        harness.settings.setBufferAhead(.minimal)
        XCTAssertEqual(harness.settings.effectiveForwardBufferSegments, 4)
    }

    func testExplicitBufferAheadIsNotOverwrittenByLegacySeekCacheOff() async throws {
        let harness = try PlayerSettingsHarness()
        harness.settings.setBufferAhead(.extended)
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playerSeekCacheEnabled.rawValue,
                value: .bool(false),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
        ]

        await harness.settings.refreshFromServer()

        XCTAssertEqual(harness.settings.bufferAhead, .extended)
        XCTAssertEqual(harness.settings.effectiveForwardBufferSegments, 75)
    }

    // MARK: - Buffer Ahead Depth

    /// Automatic stops at about three minutes. The engine's unit is nominally 4 s.
    func testEveryBufferAheadChoiceKeepsItsDepthWithSeekCacheOnAndOff() throws {
        let harness = try PlayerSettingsHarness()
        XCTAssertEqual(harness.settings.bufferAhead, .automatic, "the default")
        XCTAssertTrue(harness.settings.seekCacheEnabled, "the default")

        let depths: [(mode: BufferAheadMode, seekCacheOn: Int, seekCacheOff: Int)] = [
            (.automatic, 45, 4),
            (.minimal, 4, 4),
            (.standard, 10, 10),
            (.extended, 75, 75),
            (.unlimited, .max, .max),
        ]
        XCTAssertEqual(depths.map(\.mode), BufferAheadMode.allCases)
        for depth in depths {
            harness.settings.setBufferAhead(depth.mode)
            for (isOn, expected) in [(true, depth.seekCacheOn), (false, depth.seekCacheOff)] {
                harness.settings.setSeekCacheEnabled(isOn)
                XCTAssertEqual(
                    harness.settings.effectiveForwardBufferSegments, expected,
                    "\(depth.mode.rawValue), Seek Cache \(isOn ? "on" : "off")"
                )
            }
        }
    }

    func testABufferIsFullASegmentShortOfItsDepth() {
        let automatic = BufferAheadMode.automaticForwardBufferSegments
        XCTAssertFalse(BufferAheadMode.isFull(secondsAhead: 175, segments: automatic))
        XCTAssertTrue(BufferAheadMode.isFull(secondsAhead: 176, segments: automatic))
        XCTAssertFalse(BufferAheadMode.isFull(secondsAhead: 36_000, segments: .max), "no limit")
    }

    func testStoredBufferAheadChoiceSurvivesRelaunch() throws {
        let harness = try PlayerSettingsHarness()
        for mode in BufferAheadMode.allCases {
            harness.settings.setBufferAhead(mode)
            XCTAssertEqual(PlayerSettings(defaults: harness.defaults).bufferAhead, mode)
        }
    }

    // MARK: - Unified Subtitle "This device only" & Reset

    func testUnifiedSubtitleDeviceOverrideSeedsCompleteAppearanceAndBrightness() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleAppearance.rawValue,
                value: ["fontSize": "xlarge", "fontColor": "#facc15"],
                source: .scope(.profile),
                scope: .profile
            ),
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleBrightness.rawValue,
                value: ["sdr": 90, "hdr": 65, "dolbyVision": 55],
                source: .scope(.profile),
                scope: .profile
            ),
            EffectiveSettingValue(
                key: SettingKey.playerSubtitleSyncMs.rawValue,
                value: .int(200),
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.settings.subtitleUsesDeviceOverride)

        // Turning On seeds BOTH complete appearance AND complete `{sdr, hdr, dolbyVision}` brightness.
        harness.transport.reset()
        await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(true)

        XCTAssertTrue(harness.settings.subtitleUsesDeviceOverride)
        XCTAssertTrue(harness.settings.subtitleUsesDeviceAppearanceOverride)
        XCTAssertTrue(harness.settings.subtitleUsesDeviceBrightnessOverride)

        let timing = try XCTUnwrap(harness.transport.writesByKey()[.playerSubtitleSyncMs])
        XCTAssertEqual(timing.scope, .profileDevice)
        XCTAssertEqual(timing.value, .int(200))
        let appearanceWrite = try XCTUnwrap(harness.transport.writesByKey()[.playbackSubtitleAppearance])
        XCTAssertEqual(appearanceWrite.scope, .profileDevice)
        XCTAssertEqual(appearanceWrite.value.objectValue?["fontSize"], .string("xlarge"))
        XCTAssertEqual(appearanceWrite.value.objectValue?["fontColor"], .string("#facc15"))

        let brightnessWrite = try XCTUnwrap(harness.transport.writesByKey()[.playbackSubtitleBrightness])
        XCTAssertEqual(brightnessWrite.scope, .profileDevice)
        XCTAssertEqual(brightnessWrite.value.objectValue?["sdr"], .int(90))
        XCTAssertEqual(brightnessWrite.value.objectValue?["hdr"], .int(65))
        XCTAssertEqual(brightnessWrite.value.objectValue?["dolbyVision"], .int(55))
    }

    func testResetSubtitleStyleResetsBothAppearanceAndBrightnessAtActiveScope() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleAppearance.rawValue,
                value: ["fontSize": "small"],
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleBrightness.rawValue,
                value: ["sdr": 80, "hdr": 50, "dolbyVision": 40],
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
        ]
        await harness.settings.refreshFromServer()
        harness.transport.reset()

        await harness.settings.resetSubtitleStyle()

        XCTAssertEqual(harness.settings.subtitleAppearance, .default)
        XCTAssertEqual(harness.settings.subtitleBrightness, .default)
        XCTAssertEqual(harness.transport.writesByKey()[.playbackSubtitleAppearance]?.scope, .profileDevice)
        XCTAssertEqual(harness.transport.writesByKey()[.playbackSubtitleBrightness]?.scope, .profileDevice)
    }

    // MARK: - Combined Next Episode

    func testActiveNextEpisodeChoiceMadeOfflineSurvivesAnInheritedOff() async throws {
        let harness = try PlayerSettingsHarness()
        harness.settings.setNextEpisodeMode(.ask)
        // The initial flush can send autoplay immediately. Next Up must
        // wait for the manifest, so the first read still inherits Off.
        harness.transport.effective = [
            .init(key: SettingKey.playbackAutoPlayNext.rawValue, value: .bool(false),
                  source: .scope(.profileDevice), scope: .profileDevice),
            .init(key: SettingKey.playbackNextUpEnabled.rawValue, value: .bool(false),
                  source: .scope(.profile), scope: .profile),
        ]
        await harness.settings.refreshFromServer()
        XCTAssertEqual(harness.settings.nextEpisodeMode, .ask)
        XCTAssertEqual(harness.transport.writesByKey()[.playbackAutoPlayNext]?.value, .bool(false))
        XCTAssertEqual(harness.transport.writesByKey()[.playbackNextUpEnabled]?.value, .bool(true))
    }

    func testRecapChoiceSurvivesARefreshThatBeganBeforeTheEdit() async throws {
        let harness = try PlayerSettingsHarness()
        let gate = SettingsWriteGate()
        await gate.block()
        harness.transport.nextUpResponseGate = gate
        let refresh = Task { await harness.settings.refreshFromServer() }
        await gate.waitUntilEntered()
        harness.settings.setAutoSkipRecap(true)
        await harness.settings.flushPendingDeviceSettings()
        harness.transport.effective = [.init(
            key: SettingKey.playbackAutoSkipRecap.rawValue, value: .bool(true),
            source: .scope(.profileDevice), scope: .profileDevice
        )]
        await gate.release()
        _ = await refresh.value
        XCTAssertTrue(harness.settings.autoSkipRecap)
    }

    func testBrightnessOverrideProtectsTheDeviceDelayDuringMigration() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            .init(key: SettingKey.playbackSubtitleBrightness.rawValue, value: ["hdr": 60],
                  source: .scope(.profileDevice), scope: .profileDevice),
            .init(key: SettingKey.playerSubtitleSyncMs.rawValue, value: .int(250),
                  source: .scope(.profileDevice), scope: .profileDevice),
        ]
        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.transport.deletes().contains(.playerSubtitleSyncMs))
        XCTAssertEqual(harness.settings.subtitleSyncMs, 250)
    }

    func testEditsFromPlayerRespectABrightnessOnlyDeviceOverride() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [.init(
            key: SettingKey.playbackSubtitleBrightness.rawValue, value: ["hdr": 60],
            source: .scope(.profileDevice), scope: .profileDevice
        )]
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.subtitleUsesDeviceOverride)
        harness.settings.setSubtitleSyncMs(125)
        await harness.settings.setSubtitleAppearance(.default)
        let writes = harness.transport.writesByKey()
        XCTAssertEqual(writes[.playerSubtitleSyncMs]?.scope, .profileDevice)
        XCTAssertEqual(writes[.playerSubtitleSyncMs]?.value, .int(125))
        XCTAssertEqual(writes[.playbackSubtitleAppearance]?.scope, .profileDevice)
    }

    func testNextEpisodeCombinedStateWritesNextUpEnabledAndAutoPlayNextPreserving30sDefault() async throws {
        let harness = try PlayerSettingsHarness()
        await harness.settings.refreshFromServer()
        harness.transport.reset()

        // Ask -> next_up_enabled = true, auto_play_next = false
        harness.settings.setNextEpisodeMode(.ask)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.settings.nextEpisodeMode, .ask)
        XCTAssertEqual(harness.transport.writesByKey()[.playbackNextUpEnabled]?.value, .bool(true))
        XCTAssertEqual(harness.transport.writesByKey()[.playbackAutoPlayNext]?.value, .bool(false))
        XCTAssertNil(harness.transport.writesByKey()[.playbackNextUpPromptSeconds])
        XCTAssertEqual(harness.settings.nextUpPromptSeconds, 30)

        // Off -> next_up_enabled = false, auto_play_next = false
        harness.transport.reset()
        harness.settings.setNextEpisodeMode(.off)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.settings.nextEpisodeMode, .off)
        XCTAssertEqual(harness.transport.writesByKey()[.playbackNextUpEnabled]?.value, .bool(false))
        XCTAssertEqual(harness.transport.writesByKey()[.playbackAutoPlayNext]?.value, .bool(false))
        XCTAssertNil(harness.transport.writesByKey()[.playbackNextUpPromptSeconds])

        // Auto-play -> next_up_enabled = true, auto_play_next = true
        harness.transport.reset()
        harness.settings.setNextEpisodeMode(.autoPlay)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.settings.nextEpisodeMode, .autoPlay)
        XCTAssertEqual(harness.transport.writesByKey()[.playbackNextUpEnabled]?.value, .bool(true))
        XCTAssertEqual(harness.transport.writesByKey()[.playbackAutoPlayNext]?.value, .bool(true))
    }

    func testNextEpisodeHidesOffOnPreRevision33Server() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.nextUpEnabledRevision - 1
        await harness.settings.refreshFromServer()
        harness.transport.reset()

        XCTAssertEqual(harness.settings.availableNextEpisodeModes, [.autoPlay, .ask])

        harness.settings.setNextEpisodeMode(.ask)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertNil(harness.transport.writesByKey()[.playbackNextUpEnabled])
        XCTAssertEqual(harness.transport.writesByKey()[.playbackAutoPlayNext]?.value, .bool(false))
    }

    // MARK: - Additional Contract Safeguards

    func testPosterSizeWriteAutomaticallyClearsStaleDeviceOverride() async throws {
        let suiteName = "redesign-cards-suite-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let defaults = SharedDefaults(suite: suite, standard: suite)
        let identity = HTTPRequestIdentity(
            serverId: "server",
            serverURL: "http://settings-test.invalid",
            profileId: "profile",
            clientFamily: "mobile",
            localAccountId: "6F9619FF-8B86-D011-B42D-00C04FC964FF"
        )
        let cacheKey = identity.accountScopedKey("silo.uiCustomization", suffix: identity.clientFamily)
        let transport = FakeUICustomizationTransport(
            rows: [
                try .init(.uiCardPresentation, .profileDevice, encoding: CardPresentationPreference(posterSize: .compact)),
            ]
        )
        let preferences = UICustomizationPreferences(
            defaults: defaults,
            transport: transport,
            cacheKey: { cacheKey },
            requestIdentity: { identity },
            initialCapabilityState: .supported
        )
        await preferences.refresh()
        XCTAssertTrue(preferences.cardPresentationUsesDeviceOverride)

        await transport.fail(.deletes, with: .api(.server(status: 403, code: "forbidden", message: nil)), times: 1)
        preferences.setPosterSize(.standard)
        await preferences.waitForPendingSaves()
        XCTAssertTrue(preferences.cardPresentationUsesDeviceOverride)
        XCTAssertEqual(preferences.cardPresentation.posterSize, .compact)
        XCTAssertNotNil(preferences.syncErrorMessage)

        preferences.setPosterSize(.large)
        await preferences.waitForPendingSaves()

        let putScopes = await transport.calls(.put).compactMap(\.scope)
        let deleteScopes = await transport.calls(.delete).compactMap(\.scope)
        XCTAssertTrue(putScopes.contains(.profileClient))
        XCTAssertTrue(deleteScopes.contains(.profileDevice))
        XCTAssertEqual(preferences.cardPresentation.posterSize, .large)
        XCTAssertFalse(preferences.cardPresentationUsesDeviceOverride)
    }

    func testFailedFamilyPosterWriteKeepsLegacyDeviceOverrideIntactAndReplaysPutBeforeDelete() async throws {
        let suiteName = "redesign-cards-order-suite-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let defaults = SharedDefaults(suite: suite, standard: suite)
        let identity = HTTPRequestIdentity(
            serverId: "server",
            serverURL: "http://settings-test.invalid",
            profileId: "profile",
            clientFamily: "mobile",
            localAccountId: "6F9619FF-8B86-D011-B42D-00C04FC964FF"
        )
        let cacheKey = identity.accountScopedKey("silo.uiCustomization", suffix: identity.clientFamily)
        let transport = FakeUICustomizationTransport(
            rows: [
                try .init(.uiCardPresentation, .profileDevice, encoding: CardPresentationPreference(posterSize: .compact)),
            ]
        )

        // Part 1: Definitive server refusal of profile_client PUT must never delete profile_device.
        await transport.fail(
            .puts,
            with: .api(.server(status: 403, code: "forbidden", message: "denied"))
        )
        let preferences = UICustomizationPreferences(
            defaults: defaults,
            transport: transport,
            cacheKey: { cacheKey },
            requestIdentity: { identity },
            initialCapabilityState: .supported
        )
        await preferences.refresh()
        XCTAssertTrue(preferences.cardPresentationUsesDeviceOverride)

        preferences.setPosterSize(.large)
        await preferences.waitForPendingSaves()

        let deletesAfterRefusal = await transport.calls(.delete)
        XCTAssertTrue(deletesAfterRefusal.isEmpty, "a refused family write must leave the legacy device override intact")
        let intactDevice = await transport.stored(.uiCardPresentation, at: .profileDevice, as: CardPresentationPreference.self)
        XCTAssertEqual(intactDevice?.posterSize, .compact)
        XCTAssertTrue(preferences.cardPresentationUsesDeviceOverride)

        // Part 2: Transient offline failure + restart replay must execute PUT (.profileClient)
        // strictly BEFORE DELETE (.profileDevice).
        await transport.stopFailing()
        await transport.fail(.puts, with: .offline)
        let offline = UICustomizationPreferences(
            defaults: defaults,
            transport: transport,
            cacheKey: { cacheKey },
            requestIdentity: { identity },
            initialCapabilityState: .supported,
            writeRetryPolicy: .init(maximumAutomaticRetries: 0)
        )
        await offline.refresh()
        offline.setPosterSize(.large)
        await offline.waitForPendingSaves()

        let deletesWhileOffline = await transport.calls(.delete)
        XCTAssertTrue(deletesWhileOffline.isEmpty, "device delete must not run while family write is failing")

        await transport.stopFailing()
        let mark = await transport.steps().count
        let restarted = UICustomizationPreferences(
            defaults: defaults,
            transport: transport,
            cacheKey: { cacheKey },
            requestIdentity: { identity },
            initialCapabilityState: .supported
        )
        await restarted.retryHeldChanges()
        await restarted.waitForPendingSaves()

        let replaySteps = Array(await transport.steps().dropFirst(mark))
        let putIndex = try XCTUnwrap(replaySteps.firstIndex(of: .put(.uiCardPresentation, .succeeded)))
        let deleteIndex = try XCTUnwrap(replaySteps.firstIndex(of: .delete(.uiCardPresentation, .profileDevice, .succeeded)))
        XCTAssertLessThan(putIndex, deleteIndex, "replacement family write must succeed before device delete runs")
        XCTAssertEqual(restarted.cardPresentation.posterSize, .large)
        XCTAssertFalse(restarted.cardPresentationUsesDeviceOverride)
    }

    func testNewerPosterEditDuringAcceptedDeviceDeleteReadBackIsNotOverwrittenByStaleRead() async throws {
        let suiteName = "redesign-cards-stale-read-suite-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let defaults = SharedDefaults(suite: suite, standard: suite)
        let identity = HTTPRequestIdentity(
            serverId: "server",
            serverURL: "http://settings-test.invalid",
            profileId: "profile",
            clientFamily: "tv",
            localAccountId: "6F9619FF-8B86-D011-B42D-00C04FC964FF"
        )
        let cacheKey = identity.accountScopedKey("silo.uiCustomization", suffix: identity.clientFamily)
        let transport = FakeUICustomizationTransport(
            rows: [
                try .init(.uiCardPresentation, .profileDevice, encoding: CardPresentationPreference(posterSize: .compact)),
                try .init(.uiCardPresentation, .profileClient, encoding: CardPresentationPreference(posterSize: .standard)),
            ]
        )
        let preferences = UICustomizationPreferences(
            defaults: defaults,
            transport: transport,
            cacheKey: { cacheKey },
            requestIdentity: { identity },
            initialCapabilityState: .supported
        )
        await preferences.refresh()
        XCTAssertTrue(preferences.cardPresentationUsesDeviceOverride)
        XCTAssertEqual(preferences.cardPresentation.posterSize, .compact)

        // Park the read-back that finishAcceptedDelete starts after DELETE succeeds.
        await transport.hold(.reads)
        preferences.setPosterSize(.standard)
        await transport.waitForStarted(.read, count: 2)

        // While the stale read-back (which will return `.standard`) is parked,
        // the user explicitly selects `.large`.
        preferences.setPosterSize(.large)
        await transport.release(.reads)
        await preferences.waitForPendingSaves()

        XCTAssertEqual(
            preferences.cardPresentation.posterSize,
            .large,
            "stale read-back from an accepted delete must not overwrite a newer local poster-size edit"
        )
        XCTAssertFalse(preferences.cardPresentationUsesDeviceOverride)

        let restarted = UICustomizationPreferences(
            defaults: defaults,
            transport: transport,
            cacheKey: { cacheKey },
            requestIdentity: { identity },
            initialCapabilityState: .supported
        )
        XCTAssertEqual(restarted.cardPresentation.posterSize, .large)
    }

    func testSubtitleTrackProfileWriteClearsStaleDeviceOverride() async throws {
        let transport = FakeProfileSettingsTransport()
        transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackShowForcedSubtitles.rawValue,
                value: .bool(false),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
        ]
        let writer = ProfileSettingsWriter(transport: transport)
        let editor = ProfilePrefsEditor(writer: writer)
        await editor.load()

        await editor.setShowForcedSubtitles(true)

        XCTAssertEqual(transport.writesByKey()[.playbackShowForcedSubtitles]?.value, .bool(true))
        XCTAssertEqual(transport.deviceDeletes(), [.playbackShowForcedSubtitles])
        XCTAssertEqual(editor.showForcedSubtitles, "on")
        XCTAssertNil(editor.subtitleProfileOverrideMessage)
    }

    func testOutlineBackgroundStylePreservesSelectionAndEnablesOutlineColor() {
        XCTAssertEqual(SubtitleBackgroundStylePreset.selectableCases, [.box, .shadow, .outline, .none])

        var appearance = SubtitleAppearance.default
        appearance.backgroundStyle = .outline
        appearance.textOutline = false
        let sanitized = appearance.sanitized()
        XCTAssertEqual(sanitized.backgroundStyle, .outline)
        XCTAssertTrue(sanitized.hasOutline)
        XCTAssertTrue(AetherSubtitleRenderStyle(appearance: sanitized).drawsOutline)
        appearance.hasOutline = false
        XCTAssertEqual(appearance.backgroundStyle, .none)
        XCTAssertFalse(AetherSubtitleRenderStyle(appearance: appearance).drawsOutline)
    }

    func testStillWatchingChoicesPreserveOffListValuesLosslessly() {
        let ids = SettingsViewModel.stillWatchingChoices(including: 7).map(\.id)
        XCTAssertEqual(ids, ["0", "2", "3", "4", "5", "7"])

        let edgeIds = SettingsViewModel.stillWatchingChoices(including: 1).map(\.id)
        XCTAssertEqual(edgeIds, ["0", "1", "2", "3", "4", "5"])
    }

    #if os(iOS)
    /// Issue #1380: the card named the server by its host.
    func testAccountCardNamesTheActiveServerAsOtherScreensDo() async {
        // The host app's launch work removes servers without an account.
        _ = await SessionBootstrap.shared.localResolution(applyingAwayTimeout: false)
        let registry = ServerRegistry.shared
        let prior = registry.activeServerId
        let id = UUID().uuidString.lowercased()
        let named = "card-named-\(id)", unnamed = "card-unnamed-\(id)"
        addTeardownBlock { @MainActor in
            if let prior, registry.entry(with: prior) != nil { _ = await registry.switchTo(serverId: prior) }
            for server in [named, unnamed] { _ = await registry.remove(serverId: server) }
        }
        registry.addOrUpdate(ServerEntry(
            id: named, url: "https://named-\(id).example:8443", fetchedName: "Home", lastUsedAt: Date()))
        registry.addOrUpdate(ServerEntry(
            id: unnamed, url: "https://unnamed-\(id).example:8443", fetchedName: nil, lastUsedAt: Date()))
        let settings = SettingsViewModel()

        let switchedToNamed = await registry.switchTo(serverId: named)
        XCTAssertTrue(switchedToNamed)
        settings.activeProfile = nil
        settings.userInfo = nil
        XCTAssertEqual(settings.accountSubtitleLine, "Home")

        registry.updateFetchedName(for: named, fetchedName: "Cabin")
        XCTAssertEqual(settings.accountSubtitleLine, "Cabin", "a renamed server")

        let switchedToUnnamed = await registry.switchTo(serverId: unnamed)
        XCTAssertTrue(switchedToUnnamed)
        XCTAssertEqual(settings.accountSubtitleLine, "unnamed-\(id).example", "no name to show")
    }
    #endif

    func testWatchPartyDefaultsToOn() throws {
        let suiteName = "redesign-defaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let features = ExperimentalFeatures(defaults: defaults)
        XCTAssertTrue(features.isEnabled(.watchParty))
    }
}
