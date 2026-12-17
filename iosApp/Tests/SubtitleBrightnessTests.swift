import AetherEngine
import AVFoundation
import CoreMedia
import Foundation
import XCTest
@testable import Silo

@MainActor
final class SubtitleBrightnessTests: XCTestCase {

    // MARK: - Model & Sparse Decoding

    func testSparsePayloadMergesMissingRangesOverOneHundred() throws {
        let data = Data(#"{"hdr": 70}"#.utf8)
        let decoded = try JSONDecoder().decode(SubtitleBrightness.self, from: data)
        XCTAssertEqual(decoded, SubtitleBrightness(sdr: 100, hdr: 70, dolbyVision: 100))

        let dvOnly = SubtitleBrightness.decode(from: #"{"dolbyVision": 55}"#)
        XCTAssertEqual(dvOnly, SubtitleBrightness(sdr: 100, hdr: 100, dolbyVision: 55))
    }

    func testClampsOutOfRangeValuesAndComputesScales() {
        let clamped = SubtitleBrightness(sdr: 0, hdr: 150, dolbyVision: 50)
        XCTAssertEqual(clamped, SubtitleBrightness(sdr: 10, hdr: 100, dolbyVision: 50))
        XCTAssertEqual(SubtitleBrightness.scale(forPercent: 100), 1.0, accuracy: 0.0001)
        XCTAssertEqual(SubtitleBrightness.scale(forPercent: 50), 0.5, accuracy: 0.0001)
        XCTAssertEqual(SubtitleBrightness.scale(forPercent: 5), 0.1, accuracy: 0.0001)
        XCTAssertEqual(SubtitleBrightness.byteScale(forPercent: 100), 255)
        XCTAssertEqual(SubtitleBrightness.byteScale(forPercent: 50), 128)
        XCTAssertEqual(SubtitleBrightness.byteScale(forPercent: 10), 26)
    }

    func testLowLegibilityThresholdAndPickerPreservesOffStepValue() {
        XCTAssertTrue(SubtitleBrightness(sdr: 29, hdr: 100, dolbyVision: 100).isLowLegibilityRisk)
        XCTAssertFalse(SubtitleBrightness(sdr: 30, hdr: 30, dolbyVision: 30).isLowLegibilityRisk)
        XCTAssertEqual(
            SubtitleBrightness.pickerValues(current: 63, step: 10),
            [10, 20, 30, 40, 50, 60, 63, 70, 80, 90, 100]
        )
    }

    // MARK: - Dynamic Range Resolution

    func testDynamicRangeResolutionCoversConfirmedUnconfirmedAndServerToneMap() {
        XCTAssertEqual(
            SubtitleDynamicRange.resolve(
                engineState: .confirmed(.sdr),
                plannedSourceDynamicRange: nil,
                plannedOutputDynamicRange: nil
            ),
            .sdr
        )
        for hdrFormat in [VideoFormat.hdr10, .hdr10Plus, .hlg] {
            XCTAssertEqual(
                SubtitleDynamicRange.resolve(
                    engineState: .confirmed(hdrFormat),
                    plannedSourceDynamicRange: "hdr10",
                    plannedOutputDynamicRange: "hdr10"
                ),
                .hdr
            )
        }
        XCTAssertEqual(
            SubtitleDynamicRange.resolve(
                engineState: .unconfirmedSent(.dolbyVision),
                plannedSourceDynamicRange: nil,
                plannedOutputDynamicRange: nil
            ),
            .dolbyVision
        )
        // Server tone-mapped HDR10 -> SDR caps engine state to SDR.
        XCTAssertEqual(
            SubtitleDynamicRange.resolve(
                engineState: .confirmed(.hdr10),
                plannedSourceDynamicRange: "hdr10",
                plannedOutputDynamicRange: "sdr"
            ),
            .sdr
        )
        // A transformed DV -> HDR10 plan must NOT override local confirmed SDR
        // presentation (e.g. SDR-only display or software tone-mapping), while
        // still capping an unconfirmed DV reading down to HDR.
        XCTAssertEqual(
            SubtitleDynamicRange.resolve(
                engineState: .confirmed(.sdr),
                plannedSourceDynamicRange: "dolby_vision",
                plannedOutputDynamicRange: "hdr10"
            ),
            .sdr
        )
        XCTAssertEqual(
            SubtitleDynamicRange.resolve(
                engineState: .unconfirmedSent(.dolbyVision),
                plannedSourceDynamicRange: "dolby_vision",
                plannedOutputDynamicRange: "hdr10"
            ),
            .hdr
        )
    }

    func testLegacyMigrationPreservesBrightnessWhenBrightnessReadFailed() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleBrightness.rawValue,
                value: ["hdr": 60],
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
        ]
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.subtitleUsesDeviceBrightnessOverride)
        XCTAssertEqual(harness.settings.subtitleBrightness.hdr, 60)

        let imported = await harness.settings.importLegacySettingsIfNeeded(
            scopeID: "test-scope",
            legacySnapshot: [.playbackPreferredQuality: .string("720p")],
            effectiveByKey: [
                .playbackPreferredQuality: EffectiveSettingValue(
                    key: SettingKey.playbackPreferredQuality.rawValue,
                    value: .string("auto"),
                    source: .contractDefault,
                    scope: nil
                ),
            ],
            subtitleBrightnessReadSucceeded: false
        )
        XCTAssertTrue(imported)
        XCTAssertTrue(harness.settings.subtitleUsesDeviceBrightnessOverride)
        XCTAssertEqual(harness.settings.subtitleBrightness.hdr, 60)
    }

    func testConsecutiveStagedBrightnessMutationsComposeSynchronously() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = []
        await harness.settings.refreshFromServer()

        var first = harness.settings.subtitleBrightness
        first.sdr = 70
        harness.settings.stageSubtitleBrightness(first)

        var second = harness.settings.subtitleBrightness
        second.hdr = 50
        harness.settings.stageSubtitleBrightness(second)

        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.settings.subtitleBrightness, SubtitleBrightness(sdr: 70, hdr: 50, dolbyVision: 100))
    }

    func testUnifiedSubtitleOverrideOffClearsBrightnessWhenFollowUpReadFails() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleBrightness.rawValue,
                value: ["hdr": 60],
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
        ]
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.subtitleUsesDeviceBrightnessOverride)

        // Playback reset must NOT clear subtitle brightness (`gpt-3`).
        harness.transport.reset()
        await harness.settings.resetPlaybackDeviceOverrides()
        XCTAssertTrue(harness.settings.subtitleUsesDeviceBrightnessOverride)
        XCTAssertFalse(harness.transport.deletes().contains(.playbackSubtitleBrightness))

        harness.transport.reset()
        harness.transport.onEffectiveValues = { keys in
            harness.transport.effectiveError = keys == SettingKey.playerSubtitleBrightnessSettings
                ? .transport(description: "brightness read failed")
                : nil
        }

        await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(false)
        XCTAssertFalse(harness.settings.subtitleUsesDeviceBrightnessOverride)

        // A later brightness edit must go to profile scope, not recreate a device override.
        harness.transport.reset()
        harness.transport.onEffectiveValues = nil
        harness.transport.effectiveError = nil
        await harness.settings.setSubtitleBrightness(SubtitleBrightness(sdr: 100, hdr: 70, dolbyVision: 100))
        XCTAssertEqual(harness.transport.writesByKey()[.playbackSubtitleBrightness]?.scope, .profile)
    }

    func testRefreshSkipsStaleBrightnessWhenEditSettlesMidRefresh() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleBrightness.rawValue,
                value: ["hdr": 100],
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        await harness.settings.refreshFromServer()
        XCTAssertEqual(harness.settings.subtitleBrightness.hdr, 100)

        let gate = SettingsWriteGate()
        harness.transport.effectiveGate = gate
        await gate.block()

        let refreshTask = Task {
            await harness.settings.refreshFromServer()
        }
        await gate.waitUntilEntered()

        // While the refresh is suspended with a stale HDR=100 response pending,
        // the user edits HDR to 50 and that write settles completely.
        await harness.settings.setSubtitleBrightness(SubtitleBrightness(sdr: 100, hdr: 50, dolbyVision: 100))
        XCTAssertEqual(harness.settings.subtitleBrightness.hdr, 50)

        await gate.release()
        _ = await refreshTask.value

        XCTAssertEqual(harness.settings.subtitleBrightness.hdr, 50)
    }

    func testDiscardHeldChangesSkipsStaleBrightnessWhenEditSettlesMidRead() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleBrightness.rawValue,
                value: ["hdr": 100],
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        await harness.settings.refreshFromServer()

        let gate = SettingsWriteGate()
        harness.transport.effectiveGate = gate
        await gate.block()

        let discardTask = Task {
            await harness.settings.discardHeldDeviceSettingChanges()
        }
        await gate.waitUntilEntered()

        // A brightness edit settles before discard's stale HDR=100 read applies.
        await harness.settings.setSubtitleBrightness(SubtitleBrightness(sdr: 100, hdr: 70, dolbyVision: 100))
        XCTAssertEqual(harness.settings.subtitleBrightness.hdr, 70)

        await gate.release()
        let discarded = await discardTask.value
        XCTAssertTrue(discarded)
        XCTAssertEqual(harness.settings.subtitleBrightness.hdr, 70)
    }

    func testDiscardHeldChangesPreservesBrightnessHoldCreatedMidRead() async throws {
        let harness = try PlayerSettingsHarness(retryPolicy: .init(maximumAutomaticRetries: 0))
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playerHdrEnabled.rawValue,
                value: .bool(true),
                source: .contractDefault
            ),
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleBrightness.rawValue,
                value: ["hdr": 100],
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        await harness.settings.refreshFromServer()

        // Create an existing held change before discard starts.
        harness.transport.failNextWrites(10, with: .transport(description: "offline"))
        harness.settings.setHDREnabled(false)
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the HDR change is held") {
            harness.settings.heldDeviceSettingKeys == [.playerHdrEnabled]
        }

        let gate = SettingsWriteGate()
        harness.transport.effectiveGate = gate
        await gate.block()

        let discardTask = Task {
            await harness.settings.discardHeldDeviceSettingChanges()
        }
        await gate.waitUntilEntered()

        // A new brightness edit fails and becomes held while discard is reading.
        await harness.settings.setSubtitleBrightness(SubtitleBrightness(sdr: 100, hdr: 65, dolbyVision: 100))
        try await waitUntil("the brightness change is held") {
            Set(harness.settings.heldDeviceSettingKeys) == [.playerHdrEnabled, .playbackSubtitleBrightness]
        }
        XCTAssertEqual(harness.settings.subtitleBrightness.hdr, 65)

        await gate.release()
        let discarded = await discardTask.value
        XCTAssertTrue(discarded)
        XCTAssertTrue(harness.settings.hdrEnabled, "the earlier HDR hold must still be discarded and repainted")
        try await waitUntil("only the mid-read brightness hold remains") {
            harness.settings.heldDeviceSettingKeys == [.playbackSubtitleBrightness]
        }
        XCTAssertEqual(harness.settings.subtitleBrightness.hdr, 65)
    }

    // MARK: - Rev-32 Gating & Independent Device Override

    func testRevision31ServerDoesNotReadOrOfferSubtitleBrightness() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.subtitleBrightnessRevision - 1

        await harness.settings.refreshFromServer()

        XCTAssertFalse(harness.settings.offersSubtitleBrightness)
        XCTAssertFalse(
            harness.transport.effectiveCalls().contains(SettingKey.playerSubtitleBrightnessSettings),
            "a server older than revision 32 must not receive a brightness batch read"
        )
        XCTAssertEqual(harness.settings.subtitleBrightness, .default)
    }

    func testEditBeforeRevisionIsKnownIsNotSentOnceAnOlderServerIsUpgraded() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.subtitleBrightnessRevision - 1
        // Before any read the control is offered, so an edit can be queued.
        XCTAssertTrue(harness.settings.offersSubtitleBrightness)
        harness.settings.stageSubtitleBrightness(SubtitleBrightness(sdr: 100, hdr: 40, dolbyVision: 100))

        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.settings.offersSubtitleBrightness)
        XCTAssertEqual(harness.settings.subtitleBrightness, .default)

        // The server is upgraded later: the edit nobody could see must not overwrite the profile.
        harness.transport.revision = SettingKey.subtitleBrightnessRevision
        await harness.settings.refreshFromServer()
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertNil(harness.transport.writesByKey()[.playbackSubtitleBrightness])
    }

    func testForgottenBrightnessWriteIsNotRequeuedByARunningDrain() async throws {
        let transport = FakeSettingsTransport()
        transport.revision = SettingKey.subtitleBrightnessRevision - 1
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .seconds(30))
        _ = try await flusher.effectiveValues(keys: SettingKey.playerReadSettings)
        await transport.writeGate.block()
        // Another edit holds the drain inside the transport while the brightness op waits in it.
        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        flusher.enqueue(
            .playbackSubtitleBrightness,
            value: try SettingJSONValue.encoding(SubtitleBrightness(sdr: 100, hdr: 40, dolbyVision: 100)),
            scope: .profile
        )
        let flush = Task { await flusher.flushNow() }
        await transport.writeGate.waitUntilEntered()

        flusher.forgetPendingWrite(for: .playbackSubtitleBrightness)
        await transport.writeGate.release()
        await flush.value

        XCTAssertFalse(flusher.hasPendingWrites, "the drain must not put the forgotten brightness write back")
        XCTAssertNil(transport.writesByKey()[.playbackSubtitleBrightness])
    }

    func testNewerWriteAfterAForgetDoesNotReviveTheForgottenOne() async throws {
        let transport = FakeSettingsTransport()
        transport.revision = SettingKey.subtitleBrightnessRevision - 1
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .seconds(30))
        _ = try await flusher.effectiveValues(keys: SettingKey.playerReadSettings)
        await transport.writeGate.block()
        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        flusher.enqueue(
            .playbackSubtitleBrightness,
            value: try SettingJSONValue.encoding(SubtitleBrightness(sdr: 100, hdr: 40, dolbyVision: 100)),
            scope: .profile
        )
        let flush = Task { await flusher.flushNow() }
        await transport.writeGate.waitUntilEntered()

        flusher.forgetPendingWrite(for: .playbackSubtitleBrightness)
        // A newer write for the key, queued while the drain still holds the forgotten op, then a
        // read that finds the server upgraded before the drain reaches the key.
        flusher.enqueue(
            .playbackSubtitleBrightness,
            value: try SettingJSONValue.encoding(SubtitleBrightness(sdr: 100, hdr: 70, dolbyVision: 100)),
            scope: .profileDevice
        )
        transport.revision = SettingKey.subtitleBrightnessRevision
        _ = try await flusher.effectiveValues(keys: SettingKey.playerReadSettings)
        await transport.writeGate.release()
        await flush.value

        let brightnessScopes = transport.writes().filter { $0.key == .playbackSubtitleBrightness }.map(\.scope)
        XCTAssertEqual(brightnessScopes, [.profileDevice], "only the newer write is sent, never the forgotten profile value")
    }

    func testBrightnessDeviceOverrideIsIndependentOfAppearanceOverride() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleAppearance.rawValue,
                value: ["fontSize": "xlarge"],
                source: .scope(.profile),
                scope: .profile
            ),
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleBrightness.rawValue,
                value: ["hdr": 65, "dolbyVision": 55],
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.offersSubtitleBrightness)
        XCTAssertFalse(harness.settings.subtitleUsesDeviceAppearanceOverride)
        XCTAssertFalse(harness.settings.subtitleUsesDeviceBrightnessOverride)
        XCTAssertEqual(harness.settings.subtitleBrightness, SubtitleBrightness(sdr: 100, hdr: 65, dolbyVision: 55))

        // Enabling device override for brightness must NOT flip appearance override.
        harness.transport.reset()
        await harness.settings.setSubtitleBrightnessDeviceOverrideEnabled(true)
        XCTAssertTrue(harness.settings.subtitleUsesDeviceBrightnessOverride)
        XCTAssertFalse(harness.settings.subtitleUsesDeviceAppearanceOverride)
        XCTAssertEqual(harness.transport.writesByKey()[.playbackSubtitleBrightness]?.scope, .profileDevice)
        XCTAssertNil(harness.transport.writesByKey()[.playbackSubtitleAppearance])

        // Editing brightness writes only profile_device; editing appearance still writes profile.
        harness.transport.reset()
        var nextBrightness = harness.settings.subtitleBrightness
        nextBrightness.dolbyVision = 45
        await harness.settings.setSubtitleBrightness(nextBrightness)
        XCTAssertEqual(harness.transport.writesByKey()[.playbackSubtitleBrightness]?.scope, .profileDevice)
        XCTAssertEqual(harness.settings.effectiveSubtitleBrightness(for: .dolbyVision), 45)

        // Turning "Use Device Settings" on keeps OS captions at 100% brightness.
        harness.settings.setSubtitleMatchesSystemAppearance(true)
        XCTAssertEqual(harness.settings.effectiveSubtitleBrightness(for: .dolbyVision), 100)
        harness.settings.setSubtitleMatchesSystemAppearance(false)
        XCTAssertEqual(harness.settings.effectiveSubtitleBrightness(for: .dolbyVision), 45)

        // Turning brightness device override off clears only playback.subtitle_brightness.
        harness.transport.reset()
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleBrightness.rawValue,
                value: ["hdr": 75],
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        await harness.settings.setSubtitleBrightnessDeviceOverrideEnabled(false)
        XCTAssertEqual(harness.transport.deletes(), [.playbackSubtitleBrightness])
        XCTAssertFalse(harness.settings.subtitleUsesDeviceBrightnessOverride)
        XCTAssertEqual(harness.settings.subtitleBrightness, SubtitleBrightness(sdr: 100, hdr: 75, dolbyVision: 100))
    }

    // MARK: - Capabilities, Native HLS, and Stats Projection

    func testNativeHLSSupportsBrightnessEvenWithoutOverlayStyling() {
        let nativeHLS = PlayerBackendCapabilities.aether(
            subtitleOverlayControls: false,
            hasTextSubtitleTrack: true,
            supportsSubtitleBrightness: true
        )
        XCTAssertFalse(nativeHLS.supportsSubtitleStyling)
        XCTAssertTrue(nativeHLS.supportsSubtitleBrightness)

        let serverBurnIn = PlayerBackendCapabilities.aether(
            subtitleOverlayControls: false,
            hasTextSubtitleTrack: false,
            supportsSubtitleBrightness: false
        )
        XCTAssertFalse(serverBurnIn.supportsSubtitleBrightness)
    }

    func testHLSRenditionTextStyleScalesRGBAndPreservesAlpha() throws {
        var appearance = SubtitleAppearance.default
        appearance.fontColor = "#ffffff"
        appearance.backgroundColor = "#204080"
        appearance.backgroundStyle = .box
        appearance.backgroundOpacity = 75
        let style = AetherSubtitleRenderStyle(appearance: appearance)

        let dimmed = HLSRenditionTextStyle.attributes(for: style, brightnessPercent: 50)
        let fg = try XCTUnwrap(dimmed[kCMTextMarkupAttribute_ForegroundColorARGB as String] as? [Double])
        XCTAssertEqual(fg[0], 1.0, accuracy: 0.001, "alpha must remain unchanged")
        XCTAssertEqual(fg[1], 0.5, accuracy: 0.001)
        XCTAssertEqual(fg[2], 0.5, accuracy: 0.001)
        XCTAssertEqual(fg[3], 0.5, accuracy: 0.001)

        let bg = try XCTUnwrap(dimmed[kCMTextMarkupAttribute_CharacterBackgroundColorARGB as String] as? [Double])
        XCTAssertEqual(bg[0], 0.75, accuracy: 0.001, "box alpha must remain unchanged")
        XCTAssertEqual(bg[1], (0x20 / 255.0) * 0.5, accuracy: 0.001)
        XCTAssertEqual(bg[2], (0x40 / 255.0) * 0.5, accuracy: 0.001)
        XCTAssertEqual(bg[3], (0x80 / 255.0) * 0.5, accuracy: 0.001)

        XCTAssertNil(
            HLSRenditionTextStyle.rules(
                appearance: appearance,
                matchesSystemAppearance: true,
                brightnessPercent: 50
            )
        )
    }

    func testStatsProjectionUsesRouteDrivenDynamicRangeState() {
        let strippedProfile82 = AetherPlaybackStatsSnapshot(
            route: .loopback,
            phase: .playing,
            sourceVideoFormat: .dolbyVision,
            outputVideoFormat: .dolbyVision,
            dynamicRangeState: .confirmed(.sdr),
            sourceDVProfile: 8,
            sourceVideoWidth: 3840,
            sourceVideoHeight: 2160
        )
        let stats = AetherPlaybackStatsProjection.make(
            snapshot: strippedProfile82,
            source: AetherPlaybackStatsSourceMetadata(
                sourceURL: nil,
                delivery: "original_http",
                container: "mkv",
                playbackRate: 1
            )
        )
        XCTAssertEqual(stats.dynamicRange, "Dolby Vision Profile 8 → SDR")

        let unconfirmedTV = AetherPlaybackStatsSnapshot(
            route: .loopback,
            phase: .playing,
            sourceVideoFormat: .dolbyVision,
            outputVideoFormat: .sdr,
            dynamicRangeState: .unconfirmedSent(.dolbyVision),
            sourceDVProfile: 5,
            sourceVideoWidth: 3840,
            sourceVideoHeight: 2160
        )
        let tvStats = AetherPlaybackStatsProjection.make(
            snapshot: unconfirmedTV,
            source: AetherPlaybackStatsSourceMetadata(
                sourceURL: nil,
                delivery: "original_http",
                container: "mkv",
                playbackRate: 1
            )
        )
        XCTAssertEqual(tvStats.dynamicRange, "Dolby Vision Profile 5 (unconfirmed)")
    }
}
