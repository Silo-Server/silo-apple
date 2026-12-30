import XCTest
@testable import Silo

/// Which quality pair playback asks for on the current connection, and the
/// replan that follows a connection change.
@MainActor
final class PlaybackNetworkQualityTests: XCTestCase {
    private let mainPair = AppleQualityAxes(resolution: "2160p", bitrateKbps: nil)
    private let cellularPair = AppleQualityAxes(resolution: "auto", bitrateKbps: 10_000)
    private let lowDataPair = AppleQualityAxes(resolution: "auto", bitrateKbps: 2_000)

    /// The connection and the player the controller drives.
    private final class FakePlayer {
        var tier: PlaybackNetworkTier = .unmetered
        var pairs: [PlaybackNetworkTier: AppleQualityAxes]
        var outcomes: [PlaybackNetworkQualityController.ReplanOutcome] = []
        private(set) var replans: [AppleQualityAxes] = []

        init(main: AppleQualityAxes, cellular: AppleQualityAxes, lowData: AppleQualityAxes) {
            pairs = [.unmetered: main, .metered: cellular, .lowData: lowData]
        }

        func replan(_ axes: AppleQualityAxes) -> PlaybackNetworkQualityController.ReplanOutcome {
            replans.append(axes)
            return outcomes.isEmpty ? .issued : outcomes.removeFirst()
        }
    }

    private func makeController(
        debounce: Duration = .milliseconds(20)
    ) -> (PlaybackNetworkQualityController, FakePlayer) {
        let player = FakePlayer(main: mainPair, cellular: cellularPair, lowData: lowDataPair)
        let controller = PlaybackNetworkQualityController(
            debounce: debounce,
            tier: { player.tier },
            pair: { player.pairs[$0]! },
            replan: { player.replan($0) }
        )
        return (controller, player)
    }

    // MARK: - Which pair

    func testMobileDataHotspotsAndLowDataModeUseTheRightTierAndCeiling() async throws {
        let harness = try PlayerSettingsHarness()
        // A refresh tells the flusher the server's revision, which the
        // cellular keys' writes wait for; the values apply locally at once.
        await harness.settings.refreshFromServer()
        harness.settings.setQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "2160p")))
        harness.settings.setCellularQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "auto-10mbps")))

        let paths: [(name: String, cellular: Bool, expensive: Bool, constrained: Bool, tier: PlaybackNetworkTier, expected: AppleQualityAxes)] = [
            ("Wi-Fi", false, false, false, .unmetered, mainPair),
            ("mobile data", true, false, false, .metered, cellularPair),
            ("phone hotspot", false, true, false, .metered, cellularPair),
            ("Low Data Mode on Wi-Fi", false, false, true, .lowData, lowDataPair),
            ("Low Data Mode on cellular", true, true, true, .lowData, lowDataPair),
        ]
        for path in paths {
            let tier = PlaybackNetworkPath.tier(
                usesCellular: path.cellular,
                isExpensive: path.expensive,
                isConstrained: path.constrained
            )
            XCTAssertEqual(tier, path.tier, path.name)
            XCTAssertEqual(
                PlaybackNetworkPath.isMetered(usesCellular: path.cellular, isExpensive: path.expensive, isConstrained: path.constrained),
                path.tier.isMetered,
                path.name
            )

            let axes = harness.settings.playbackQualityAxes(for: tier)
            #if os(iOS)
            XCTAssertEqual(axes, path.expected, path.name)
            #else
            // Apple TV and Mac are never on mobile data.
            XCTAssertEqual(axes, mainPair, path.name)
            #endif

            // Sent as stored: the resolution as the preference, the cap as
            // `bandwidth_cap_kbps`.
            let selection = ApplePlaybackQuality.protocolV3Selection(axes: axes)
            XCTAssertEqual(selection.serverPreference, axes.resolution, path.name)
            XCTAssertEqual(selection.bandwidthCapKbps, axes.bitrateKbps, path.name)
            XCTAssertFalse(selection.isServerOwned, path.name)
        }

        #if os(iOS)
        // Low Data Mode caps an uncapped cellular override to 2 Mbps without changing resolution.
        harness.settings.setCellularQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "auto")))
        XCTAssertEqual(harness.settings.playbackQualityAxes(for: .metered), .auto)
        XCTAssertEqual(harness.settings.playbackQualityAxes(for: .lowData), AppleQualityAxes(resolution: "auto", bitrateKbps: 2_000))

        // A stricter cellular override (480p / 1.5 Mbps) is never raised by Low Data Mode.
        harness.settings.setCellularQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "480p")))
        XCTAssertEqual(harness.settings.playbackQualityAxes(for: .lowData), AppleQualityAxes(resolution: "480p", bitrateKbps: 1_500))
        #endif
    }

    func testASettingsPairIsSentExactly() {
        // 1080p at 6 Mbps sits below every 1080p rung of the in-player
        // ladder. The resolution and the cap still go out unchanged.
        let selection = ApplePlaybackQuality.protocolV3Selection(
            axes: AppleQualityAxes(resolution: "1080p", bitrateKbps: 6_000)
        )
        XCTAssertEqual(selection.serverPreference, "1080p")
        XCTAssertEqual(selection.bandwidthCapKbps, 6_000)

        let auto = ApplePlaybackQuality.protocolV3Selection(axes: .auto)
        XCTAssertEqual(auto.serverPreference, "auto")
        XCTAssertNil(auto.bandwidthCapKbps)
        XCTAssertEqual(auto.clientQualityId, ApplePlaybackQuality.autoId)
    }

    // MARK: - In-player Auto and the next episode

    /// Picking Auto in the player hands the choice back to the server and
    /// keeps the saved cap for the connection, or none for "No limit".
    func testAutoPickedInThePlayerKeepsTheSavedCapForTheConnection() async throws {
        let harness = try PlayerSettingsHarness()
        await harness.settings.refreshFromServer()
        harness.settings.setQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "1080p-high")))
        harness.settings.setCellularQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "auto-10mbps")))

        func autoPick(tier: PlaybackNetworkTier) -> ApplePlaybackV3QualitySelection {
            ApplePlaybackQuality.protocolV3Selection(
                requestedQualityId: ApplePlaybackQuality.autoId,
                availableQualities: [],
                autoBandwidthCapKbps: harness.settings.playbackQualityAxes(for: tier).bitrateKbps
            )
        }

        let wifi = autoPick(tier: .unmetered)
        XCTAssertEqual(wifi.serverPreference, "auto")
        XCTAssertEqual(wifi.bandwidthCapKbps, 10_000, "the main pair's cap on Wi-Fi")
        #if os(iOS)
        XCTAssertEqual(autoPick(tier: .metered).bandwidthCapKbps, 10_000, "the cellular pair's cap on mobile data")
        XCTAssertEqual(autoPick(tier: .lowData).bandwidthCapKbps, 2_000, "Low Data Mode ceiling")
        #endif

        harness.settings.setMaxBitrateKbps(nil)
        XCTAssertNil(autoPick(tier: .unmetered).bandwidthCapKbps, "\"No limit\" sends no cap")
    }

    /// A fixed in-player pick applies to its title, reloads included, and
    /// never to the next episode, which starts on the saved settings for the
    /// connection. Picking Auto is not such a pick.
    func testAnInPlayerPickAppliesToItsTitleOnly() {
        let model = PlayerViewModel()
        defer { model.cleanup() }

        model.recordViewerQualityPick("720p", forContentId: "episode-1", networkTier: .unmetered)
        XCTAssertTrue(model.viewerQualityPickApplies(toContentId: "episode-1"), "a reload keeps it")
        XCTAssertFalse(model.viewerQualityPickApplies(toContentId: "episode-2"), "the next episode does not")

        // With no override, the next episode asks for the saved pair as
        // stored: no cap fabricated from the played source.
        var start = PlaybackSessionBridge.startQuality(
            preferredQualityOverride: nil,
            settingsQuality: .auto
        )
        XCTAssertNil(start.preferredQuality, "Auto")
        XCTAssertNil(start.bandwidthCapKbps)
        start = PlaybackSessionBridge.startQuality(
            preferredQualityOverride: nil,
            settingsQuality: AppleQualityAxes(resolution: "720p", bitrateKbps: 2_000)
        )
        XCTAssertEqual(start.preferredQuality, "720p")
        XCTAssertEqual(start.bandwidthCapKbps, 2_000)

        // A reload of the picked title keeps the rung and its own cap.
        start = PlaybackSessionBridge.startQuality(
            preferredQualityOverride: "720p",
            settingsQuality: .auto
        )
        XCTAssertEqual(start.preferredQuality, "720p")
        XCTAssertEqual(start.bandwidthCapKbps, 2_000)

        model.recordViewerQualityPick(ApplePlaybackQuality.autoId, forContentId: "episode-1", networkTier: .unmetered)
        XCTAssertFalse(model.viewerQualityPickApplies(toContentId: "episode-1"), "Auto follows the saved settings")
        // A reload after an Auto pick keeps Auto with the saved cap.
        start = PlaybackSessionBridge.startQuality(
            preferredQualityOverride: ApplePlaybackQuality.autoId,
            settingsQuality: AppleQualityAxes(resolution: "1080p", bitrateKbps: 20_000)
        )
        XCTAssertEqual(start.preferredQuality, ApplePlaybackQuality.autoId)
        XCTAssertEqual(start.bandwidthCapKbps, 20_000)
    }

    /// Auto lights only while the session's preference is auto, a fixed rung
    /// only when the viewer picked it, and a fixed saved resolution lights
    /// nothing, even beside a rung of the same name, so Auto stays a choice.
    func testTheMenuLightsAutoOnlyForAnAutoPreference() {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        model.qualityOptions = ApplePlaybackQuality.playbackOptions(serverQualities: [
            PlaybackV3AvailableQuality(label: "1080p-high", displayName: "1080p High", height: 1080, bitrateKbps: 10_000, preservesSource: false),
            PlaybackV3AvailableQuality(label: "720p", displayName: "720p", height: 720, bitrateKbps: 2_000, preservesSource: false),
        ])

        model.activeQualityId = ApplePlaybackQuality.autoId
        XCTAssertEqual(model.highlightedQualityOptionId, ApplePlaybackQuality.autoId)

        // Saved 1080p, source plays as-is: the session's id is the saved rung.
        model.activeQualityId = "1080p-high"
        XCTAssertNil(model.highlightedQualityOptionId)
        model.activeQualityId = "720p"
        XCTAssertNil(model.highlightedQualityOptionId, "a saved 720p does not light the plan's 720p row")

        model.recordViewerQualityPick("720p", forContentId: "episode-1", networkTier: .unmetered)
        XCTAssertEqual(model.highlightedQualityOptionId, "720p", "the rung the viewer picked lights")
    }

    /// With `plan_active_quality_v1` the server names the row: a saved
    /// setting lights the rung the plan delivers, Auto still lights only for
    /// an auto preference, and a local id that shares a server rung's name
    /// lights nothing when the server names no row.
    func testTheServerNamesTheLitRow() {
        let options = ApplePlaybackQuality.playbackOptions(serverQualities: [
            PlaybackV3AvailableQuality(label: "1080p-medium", displayName: "1080p Medium", height: 1080, bitrateKbps: 6_000, preservesSource: false),
            PlaybackV3AvailableQuality(label: "1080p-low", displayName: "1080p Low", height: 1080, bitrateKbps: 3_000, preservesSource: false),
            PlaybackV3AvailableQuality(label: "720p-medium", displayName: "720p Medium", height: 720, bitrateKbps: 2_000, preservesSource: false),
        ])
        func lit(_ session: String, server: String?, reports: Bool = true, pick: String? = nil) -> String? {
            ApplePlaybackQuality.highlightedOptionId(
                sessionQualityId: session,
                viewerPickId: pick,
                planActiveQuality: server,
                planReportsActiveQuality: reports,
                options: options
            )
        }

        // Saved 1080p at 3 Mbps joins as the local 8 Mbps rung.
        XCTAssertEqual(lit("1080p-8", server: "1080p-low"), "1080p-low")
        XCTAssertEqual(lit("1080p-8", server: "720p-medium"), "720p-medium", "a cap the server held to 720p")
        XCTAssertNil(lit("1080p-8", server: nil), "the source plays, or an encode between rungs")
        XCTAssertNil(lit("1080p-medium", server: nil), "Apple's 12 Mbps 1080p-medium is not the server's")
        XCTAssertNil(lit("1080p-8", server: "480p"), "a row the menu doesn't list")
        XCTAssertEqual(lit(ApplePlaybackQuality.autoId, server: "720p-medium"), ApplePlaybackQuality.autoId)

        // An older server says nothing: only the viewer's own pick lights.
        XCTAssertNil(lit("1080p-medium", server: nil, reports: false))
        XCTAssertEqual(lit("720p-medium", server: nil, reports: false, pick: "720p-medium"), "720p-medium")
    }

    func testThePlanDecodesItsActiveQuality() throws {
        var object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var plan = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        XCTAssertNil(try PlaybackV3FixtureTestSupport.v2Plan(plan).activeQuality)
        plan["active_quality"] = "1080p-low"
        object["playback_plan"] = plan
        XCTAssertEqual(try PlaybackV3FixtureTestSupport.v2Decision(object).playbackPlan?.activeQuality, "1080p-low")
    }

    /// One quality switch at a time: a pick while one is in flight is ignored
    /// rather than racing it and clearing its state. (Without the guard this
    /// model, with no session, would end the switch with an error.)
    func testAPickDuringAnInFlightSwitchIsIgnored() {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        model.isQualitySwitching = true
        model.switchQuality("720p")
        XCTAssertTrue(model.isQualitySwitching, "the first switch still owns the state")
        XCTAssertNil(model.qualitySwitchError)
    }

    // MARK: - Resume and hand-picked versions

    private static let versions = [version(1, "2160p"), version(2, "1080p")]

    private static func version(_ fileId: Int, _ resolution: String) -> FileVersion {
        FileVersion(
            fileId: fileId,
            fileName: "version-\(fileId).mkv",
            resolution: resolution,
            codecVideo: "h264",
            codecAudio: "aac",
            hdr: false,
            container: "mkv",
            fileSize: 1_000,
            duration: 120,
            bitrate: 8_000_000,
            videoTracks: nil,
            audioTracks: nil,
            subtitleTracks: nil,
            chapters: nil,
            effectiveAudioTrackIndex: nil,
            effectiveAudioLanguage: nil
        )
    }

    private func start(
        requestedFileId: Int? = nil,
        pinsVersion: Bool = false,
        lastFileId: Int? = 2,
        resuming: Bool,
        override: String? = nil,
        settings: AppleQualityAxes
    ) -> PlaybackSessionBridge.StartSelection {
        PlaybackSessionBridge.startSelection(
            versions: Self.versions,
            requestedFileId: requestedFileId,
            lastFileId: lastFileId,
            lastFileInProgress: false,
            prefersLastUsedVersion: resuming,
            pinsRequestedVersion: pinsVersion,
            startsAtFirstPart: false,
            preferredQualityOverride: override,
            settingsQuality: settings
        )
    }

    /// Resuming from Continue Watching plays the last-played file but asks
    /// for the saved quality, not that file's resolution, so Auto still
    /// follows the connection and the menu lights Auto.
    func testAResumePlaysTheLastFileAtTheSavedQuality() {
        var resumed = start(resuming: true, settings: .auto)
        XCTAssertEqual(resumed.version.fileId, 2)
        XCTAssertEqual(resumed.source, .lastUsed)
        XCTAssertNil(resumed.qualityPreference, "Auto, not the file's 1080p")
        XCTAssertNil(resumed.bandwidthCapKbps)

        let model = PlayerViewModel()
        defer { model.cleanup() }
        model.activeQualityId = ApplePlaybackQuality.protocolV3QualityId(resumed.qualityPreference)
        XCTAssertEqual(model.highlightedQualityOptionId, ApplePlaybackQuality.autoId)

        // On mobile data the resume asks for the cellular pair.
        resumed = start(resuming: true, settings: cellularPair)
        XCTAssertEqual(resumed.version.fileId, 2)
        XCTAssertNil(resumed.qualityPreference, "Auto")
        XCTAssertEqual(resumed.bandwidthCapKbps, 10_000)
    }

    /// A version picked by hand plays that file; the saved quality still
    /// caps it, and an in-player pick carried to a reload still wins.
    func testAHandPickedVersionPlaysAtTheSavedQuality() {
        var picked = start(requestedFileId: 1, resuming: false, settings: .auto)
        XCTAssertEqual(picked.version.fileId, 1)
        XCTAssertEqual(picked.source, .requested)
        XCTAssertNil(picked.qualityPreference, "Auto, not the file's 2160p")

        picked = start(requestedFileId: 1, resuming: false, settings: cellularPair)
        XCTAssertEqual(picked.version.fileId, 1)
        XCTAssertNil(picked.qualityPreference)
        XCTAssertEqual(picked.bandwidthCapKbps, 10_000)

        picked = start(requestedFileId: 1, resuming: true, override: "1080p", settings: .auto)
        XCTAssertEqual(picked.version.fileId, 1, "the requested file wins over the last-played one")
        XCTAssertEqual(picked.qualityPreference, "1080p")
    }

    /// Only a version the viewer picked, while it is the file starting,
    /// keeps that file for the attempt (`allow_alternate_versions` false), so
    /// the server cannot swap in a lower version for Auto's budget. Any other
    /// start leaves the server free to.
    func testOnlyAPickedVersionKeepsItsFile() {
        let rows: [(name: String, requested: Int?, picked: Bool, resuming: Bool, keeps: Bool)] = [
            ("picked version", 1, true, false, true),
            ("picked version on a resume", 1, true, true, true),
            ("picked file is gone, a ranked one starts", 99, true, false, false),
            ("file sent only for a track pick", 1, false, false, false),
            ("default play", nil, false, false, false),
            ("Continue Watching's last-played file", nil, false, true, false),
        ]
        for row in rows {
            let selection = start(
                requestedFileId: row.requested,
                pinsVersion: row.picked,
                resuming: row.resuming,
                settings: .auto
            )
            XCTAssertEqual(selection.keepsVersion, row.keeps, row.name)
        }
    }

    /// When the last-played file is gone, a resume falls back to Auto for
    /// the saved quality, as a fresh start does, not to the resolution it
    /// last played.
    func testAResumeWhoseFileIsGoneFallsBackToAuto() {
        let resumed = start(lastFileId: 99, resuming: true, settings: .auto)
        XCTAssertEqual(resumed.version.fileId, 1)
        XCTAssertEqual(resumed.source, .ranked)
        XCTAssertNil(resumed.qualityPreference)
    }

    // MARK: - Replanning on a connection change

    func testMovingOntoAndOffMobileDataAndLowDataModeReplansWithThatTiersPair() {
        let (controller, player) = makeController()
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)

        player.tier = .metered
        controller.checkConnection()
        XCTAssertEqual(player.replans, [cellularPair])
        XCTAssertEqual(controller.sessionTier, .metered)

        // The same connection again changes nothing.
        controller.checkConnection()
        XCTAssertEqual(player.replans, [cellularPair])

        // Enabling Low Data Mode tightens to 2 Mbps.
        player.tier = .lowData
        controller.checkConnection()
        XCTAssertEqual(player.replans, [cellularPair, lowDataPair])
        XCTAssertEqual(controller.sessionTier, .lowData)

        // Turning Low Data Mode off returns to 10 Mbps cellular.
        player.tier = .metered
        controller.checkConnection()
        XCTAssertEqual(player.replans, [cellularPair, lowDataPair, cellularPair])
        XCTAssertEqual(controller.sessionTier, .metered)

        player.tier = .unmetered
        controller.checkConnection()
        XCTAssertEqual(player.replans, [cellularPair, lowDataPair, cellularPair, mainPair])
        XCTAssertEqual(controller.sessionTier, .unmetered)
    }

    func testAFixedRungTheViewerPickedHoldsForItsTitle() {
        let (controller, player) = makeController()
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)
        controller.viewerDidPickQuality()

        player.tier = .metered
        controller.connectionDidChange()
        XCTAssertFalse(controller.hasPendingCheck, "nothing waits to override the viewer's choice")
        controller.checkConnection()
        XCTAssertTrue(player.replans.isEmpty)

        // A reload of the same title keeps the pick.
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: true)
        controller.checkConnection()
        XCTAssertTrue(player.replans.isEmpty)

        // The next title starts on the saved settings and follows the
        // connection again.
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)
        controller.checkConnection()
        XCTAssertEqual(player.replans, [cellularPair])
    }

    /// An Auto pick records the tier of the connection its request was built
    /// for, not the live one, so a change while the request was out is still
    /// corrected by the next check.
    func testAnAutoPickRecordsTheConnectionItsRequestWasBuiltFor() throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let modelController = try XCTUnwrap(model.networkQuality)
        modelController.sessionStarted(tier: .unmetered, keepsViewerPick: false)
        model.recordViewerQualityPick(ApplePlaybackQuality.autoId, forContentId: "movie", networkTier: .metered)
        XCTAssertEqual(modelController.sessionTier, .metered)
        model.recordViewerQualityPick(ApplePlaybackQuality.autoId, forContentId: "movie", networkTier: .lowData)
        XCTAssertEqual(modelController.sessionTier, .lowData)
        model.recordViewerQualityPick(ApplePlaybackQuality.autoId, forContentId: "movie", networkTier: .unmetered)
        XCTAssertEqual(modelController.sessionTier, .unmetered)

        // Wi-Fi when the request was built, mobile data when it committed.
        let (controller, player) = makeController()
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)
        player.tier = .metered
        controller.viewerDidPickAuto(tier: .unmetered)
        controller.checkConnection()
        XCTAssertEqual(player.replans, [cellularPair])
    }

    /// A change that lands while the first load is still starting waits and
    /// is checked again rather than being dropped.
    func testAConnectionChangeDuringStartupWaits() {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        model.isLoading = true
        XCTAssertEqual(model.replanForConnectionChange(cellularPair), .busy)
        model.isLoading = false
        XCTAssertEqual(model.replanForConnectionChange(cellularPair), .unavailable, "no session to replan")
    }

    /// Only an original file known to fit the other pair is kept. Anything
    /// less certain asks the server.
    func testOnlyAnOriginalThatFitsTheOtherPairIsKept() throws {
        let fits = try originalPlan()
        XCTAssertTrue(cellularPair.keepOriginal(of: fits))
        XCTAssertTrue(mainPair.keepOriginal(of: fits))
        XCTAssertTrue(AppleQualityAxes.auto.keepOriginal(of: fits))
        XCTAssertTrue(AppleQualityAxes(resolution: "1080p", bitrateKbps: 3_500).keepOriginal(of: fits), "both limits met exactly")

        XCTAssertFalse(lowDataPair.keepOriginal(of: fits), "Low Data Mode's 2 Mbps is under the file's bitrate")
        XCTAssertFalse(AppleQualityAxes(resolution: "720p", bitrateKbps: nil).keepOriginal(of: fits))
        XCTAssertFalse(AppleQualityAxes(resolution: "480p", bitrateKbps: nil).keepOriginal(of: try originalPlan(source: ["height": 480])),
                       "the server's 480p stops at 1.5 Mbps")
        for delivery in ["server_remux_hls", "server_remux_progressive", "server_transcode_hls"] {
            XCTAssertFalse(AppleQualityAxes.auto.keepOriginal(of: try originalPlan { $0["delivery"] = delivery }), delivery)
        }
        XCTAssertFalse(AppleQualityAxes.auto.keepOriginal(of: try originalPlan(source: ["bitrate_kbps": nil])))
        XCTAssertFalse(AppleQualityAxes.auto.keepOriginal(of: try originalPlan(source: ["height": nil])))
        XCTAssertFalse(AppleQualityAxes.auto.keepOriginal(of: try originalPlan { $0["effective_media_file_id"] = "999999" }))
        XCTAssertFalse(AppleQualityAxes.auto.keepOriginal(of: try originalPlan {
            $0["bandwidth_limit"] = ["kbps": 4_000, "source": "observed_rebuffer", "expires_at": "2030-01-07T23:55:00Z"]
        }))
    }

    /// The player carries on with an original that fits, now under the other
    /// pair's quality, and still replans for one that doesn't.
    func testAnOriginalThatFitsPlaysOnAcrossAConnectionChange() throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let plan = try originalPlan()
        let prepared = PreparedPlaybackV3(
            playbackAttemptId: "attempt", planAttemptId: "plan", planAttemptKey: plan.planAttemptKey,
            outputContextId: nil, serverFeatures: [], plan: plan)
        model.installPlayingProtocolV3(watchDetail: watchDetail(), prepared: prepared)
        model.adoptBufferingPlan(prepared, sessionId: "session", activeQualityId: "2160p")
        model.activeQualityId = "2160p"
        model.isLoading = false
        var cleanWindowRestarts = 0
        model.bufferingQuality.onCleanWindowRestart = { cleanWindowRestarts += 1 }
        let network = BandwidthProbeScheduler.shared.network.key
        model.upstreamMeter.note(totalBytes: 0, atMs: 0, networkKey: "other network")

        XCTAssertEqual(model.replanForConnectionChange(cellularPair), .kept)
        model.upstreamMeter.note(totalBytes: 250_000, atMs: 1_000, networkKey: network)
        XCTAssertEqual(model.upstreamMeter.throughputKbps, 2_000, "the new connection is measured")
        XCTAssertEqual(cleanWindowRestarts, 1)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.activeQualityId, "auto")
        XCTAssertEqual(model.bufferingQuality.clientReplan(operation: "track_change")?.qualityPreference, "auto",
                       "buffering is judged as Auto from here on")

        XCTAssertEqual(model.replanForConnectionChange(lowDataPair), .issued)
        XCTAssertTrue(model.isLoading)
    }

    /// A stream from the server's address on the home network can't follow
    /// the device off it, and plays on while the address is in use.
    func testAnOriginalFromTheHomeNetworkIsKeptOnlyWhileOnIt() throws {
        let route = LocalRoute(serverID: "server", savedOrigin: "https://silo.example",
                               localOrigin: "https://192.0.2.10:8443", generation: .max)
        let previousRoute = LocalRoute.active
        defer { LocalRoute.publish(previousRoute) }
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let plan = try originalPlan()
        let prepared = PreparedPlaybackV3(
            playbackAttemptId: "attempt", planAttemptId: "plan", planAttemptKey: plan.planAttemptKey,
            outputContextId: nil, serverFeatures: [], plan: plan)
        model.installPlayingProtocolV3(
            watchDetail: watchDetail(), prepared: prepared,
            localRoute: route)
        model.isLoading = false
        LocalRoute.publish(route)
        XCTAssertEqual(model.replanForConnectionChange(cellularPair), .kept)
        LocalRoute.publish(nil)
        XCTAssertEqual(model.replanForConnectionChange(cellularPair), .issued)
    }

    private func watchDetail() -> WatchDetail {
        WatchDetail(
            contentId: "movie", type: "movie", title: "Movie", year: nil, overview: nil,
            versions: [], subtitles: nil, intro: nil, credits: nil, userData: nil,
            seriesId: nil, seriesTitle: nil, seasonNumber: nil, episodeNumber: nil,
            effectiveSubtitleLanguage: nil, effectiveSubtitleMode: nil,
            effectiveShowForcedSubtitles: nil, effectiveSubtitleTrackSignature: nil)
    }

    /// A 1080p, 3.5 Mbps file sent as it is.
    private func originalPlan(
        source changes: [String: Any?] = [:], _ change: (inout [String: Any]) -> Void = { _ in }
    ) throws -> PlaybackV3Plan {
        let object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var plan = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        var source = try XCTUnwrap(plan["source"] as? [String: Any])
        source["bitrate_kbps"] = 3_500
        source["height"] = 1_080
        for (key, value) in changes { source[key] = value }
        plan["source"] = source
        plan["delivery"] = "original_http"
        plan["effective_media_file_id"] = plan["requested_media_file_id"]
        change(&plan)
        return try PlaybackV3FixtureTestSupport.v2Plan(plan)
    }

    /// Kept counts as followed: the next change is compared with the
    /// connection the session is on now.
    func testAKeptStreamFollowsTheConnection() {
        let (controller, player) = makeController()
        player.outcomes = [.kept]
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)
        player.tier = .metered
        controller.checkConnection()
        XCTAssertEqual(controller.sessionTier, .metered)
        XCTAssertFalse(controller.hasPendingCheck)
        controller.checkConnection()
        XCTAssertEqual(player.replans, [cellularPair])
        player.tier = .lowData
        controller.checkConnection()
        XCTAssertEqual(player.replans, [cellularPair, lowDataPair])
    }

    func testPickingAutoKeepsFollowingTheConnection() {
        let (controller, player) = makeController()
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)
        controller.viewerDidPickQuality()
        controller.viewerDidPickAuto(tier: .unmetered)
        XCTAssertFalse(controller.viewerPickedQuality)

        player.tier = .metered
        controller.checkConnection()
        XCTAssertEqual(player.replans, [cellularPair])

        // Auto picked after moving onto mobile data already uses that tier's
        // cap, so the pending change has nothing left to reload.
        let (other, otherPlayer) = makeController()
        other.sessionStarted(tier: .unmetered, keepsViewerPick: false)
        otherPlayer.tier = .metered
        other.viewerDidPickAuto(tier: .metered)
        other.checkConnection()
        XCTAssertTrue(otherPlayer.replans.isEmpty)
        XCTAssertEqual(other.sessionTier, .metered)
    }

    /// A connection change that lands while a fixed pick is active and an Auto
    /// switch is in flight is dropped by `connectionDidChange()`. Once the Auto
    /// pick commits, the controller reconciles the committed tier with the live
    /// connection so Low Data Mode's 2 Mbps ceiling still applies; a commit
    /// whose tier still matches the live connection schedules nothing.
    func testAnAutoPickReconcilesAConnectionChangeThatLandedWhileInFlight() async throws {
        let (controller, player) = makeController()
        controller.sessionStarted(tier: .metered, keepsViewerPick: false)
        controller.viewerDidPickQuality()

        // Connection moves to Low Data Mode while the fixed pick is still in
        // force (e.g., while an Auto switch built for `.metered` is in flight).
        player.tier = .lowData
        controller.connectionDidChange()
        XCTAssertFalse(controller.hasPendingCheck, "dropped while fixed pick is active")

        // Auto commits with the request-time `.metered` tier: schedules a check
        // and replans to the 2 Mbps Low Data Mode ceiling.
        controller.viewerDidPickAuto(tier: .metered)
        XCTAssertTrue(controller.hasPendingCheck, "reconciles mismatch between committed and live tier")
        try await waitUntil("the reconciled check runs") { !controller.hasPendingCheck }
        XCTAssertEqual(player.replans, [lowDataPair])
        XCTAssertEqual(controller.sessionTier, .lowData)

        // When the committed tier still matches the live connection, no check
        // or replan is scheduled.
        controller.viewerDidPickQuality()
        controller.viewerDidPickAuto(tier: .lowData)
        XCTAssertFalse(controller.hasPendingCheck)
        XCTAssertEqual(player.replans, [lowDataPair])
    }

    func testAChangeIsFollowedOnlyOnceItHolds() async throws {
        let (controller, player) = makeController()
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)

        // A flap that comes back inside the wait reloads nothing.
        player.tier = .metered
        controller.connectionDidChange()
        player.tier = .unmetered
        controller.connectionDidChange()
        try await waitUntil("the flap's check runs") { !controller.hasPendingCheck }
        XCTAssertTrue(player.replans.isEmpty)

        // Two reports of one change reload once.
        player.tier = .metered
        controller.connectionDidChange()
        controller.connectionDidChange()
        try await waitUntil("the change's check runs") { !controller.hasPendingCheck }
        XCTAssertEqual(player.replans, [cellularPair])
    }

    /// Wi-Fi Assist or a roam between access points can put the phone's path
    /// on cellular for several seconds while Wi-Fi stays connected. Each
    /// follow is a full reload, so a blip of that length must reload nothing.
    func testABlipOfSeveralSecondsReloadsNothing() async throws {
        let player = FakePlayer(main: mainPair, cellular: cellularPair, lowData: lowDataPair)
        let controller = PlaybackNetworkQualityController(
            tier: { player.tier },
            pair: { player.pairs[$0]! },
            replan: { player.replan($0) }
        )
        defer { controller.stop() }
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)

        player.tier = .metered
        controller.connectionDidChange()
        try await Task.sleep(for: .seconds(5))
        XCTAssertTrue(player.replans.isEmpty, "a five-second blip did not hold long enough to follow")
        XCTAssertTrue(controller.hasPendingCheck)

        player.tier = .unmetered
        controller.connectionDidChange()
        XCTAssertTrue(player.replans.isEmpty)
    }

    func testPairsThatMatchNeedNoReplan() {
        let (controller, player) = makeController()
        player.pairs[.metered] = mainPair
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)

        player.tier = .metered
        controller.checkConnection()

        XCTAssertTrue(player.replans.isEmpty)
        XCTAssertEqual(controller.sessionTier, .metered)
    }

    func testABusyPlayerIsAskedAgainAfterTheWait() async throws {
        let (controller, player) = makeController()
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)
        player.outcomes = [.busy]

        player.tier = .metered
        controller.checkConnection()
        XCTAssertEqual(controller.sessionTier, .unmetered, "nothing was replanned yet")

        try await waitUntil("the retry replans") { player.replans.count == 2 }
        XCTAssertEqual(player.replans, [cellularPair, cellularPair])
        XCTAssertEqual(controller.sessionTier, .metered)
    }

    /// While the player plays what it has, the change is asked for again and
    /// again, and made once the player lets it.
    func testAHeldChangeIsMadeOnceTheBufferRunsLow() async throws {
        let (controller, player) = makeController()
        var ended = 0
        controller.onHoldEnded = { ended += 1 }
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)
        player.outcomes = [.held, .held]

        player.tier = .metered
        controller.checkConnection()
        XCTAssertEqual(controller.sessionTier, .unmetered)
        XCTAssertEqual(ended, 0)

        try await waitUntil("the change is made") { controller.sessionTier == .metered }
        XCTAssertEqual(player.replans, [cellularPair, cellularPair, cellularPair])
        XCTAssertEqual(ended, 1)
    }

    /// The way back drops a held change without waiting. A third connection
    /// has to hold like any other.
    func testAHeldChangeIsDroppedWhenItsReasonGoes() {
        let ways: [(name: String, happens: (PlaybackNetworkQualityController, FakePlayer) -> Void)] = [
            ("the old connection returns", { $1.tier = .unmetered; $0.connectionDidChange() }),
            ("the viewer picks a quality", { controller, _ in controller.viewerDidPickQuality() }),
            ("the viewer picks Auto", { controller, _ in controller.viewerDidPickAuto(tier: .metered) }),
            ("a Watch Party or the end", { controller, _ in controller.stop() }),
        ]
        for way in ways {
            let (controller, player) = makeController(debounce: .seconds(30))
            var ended = 0
            controller.onHoldEnded = { ended += 1 }
            controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)
            player.outcomes = [.held]
            player.tier = .metered
            controller.checkConnection()
            XCTAssertTrue(controller.hasPendingCheck, way.name)

            way.happens(controller, player)
            XCTAssertEqual(ended, 1, way.name)
            XCTAssertFalse(controller.hasPendingCheck, way.name)
            XCTAssertEqual(player.replans, [cellularPair], way.name)
        }

        let (controller, player) = makeController(debounce: .seconds(30))
        defer { controller.stop() }
        controller.sessionStarted(tier: .metered, keepsViewerPick: false)
        player.outcomes = [.held]
        player.tier = .lowData
        controller.checkConnection()
        player.tier = .unmetered
        controller.connectionDidChange()
        XCTAssertEqual(player.replans, [lowDataPair], "Wi-Fi for a moment reloads nothing")
        XCTAssertTrue(controller.hasPendingCheck)
    }

    /// A third connection has yet to last, but the buffer runs low meanwhile.
    func testAHeldChangeIsMadeOnTimeWhileANewerConnectionSettles() async throws {
        for outcome in [PlaybackNetworkQualityController.ReplanOutcome.issued, .kept] {
            let (controller, player) = makeController(debounce: .seconds(30))
            defer { controller.stop() }
            controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)
            player.outcomes = [.held, outcome]
            player.tier = .metered
            controller.checkConnection()
            player.tier = .lowData
            controller.connectionDidChange()

            try await waitUntil("the held change is made") { player.replans.count == 2 }
            XCTAssertEqual(player.replans, [cellularPair, cellularPair], "not the one that has yet to last")
            XCTAssertEqual(controller.sessionTier, .metered)
            XCTAssertTrue(controller.hasPendingCheck, "the newer one is followed if it lasts")
        }
    }

    /// The settings can change during a wait, so that it has nothing to wait
    /// for. A newer connection that has yet to last is followed all the same.
    func testANewerConnectionIsFollowedWhenAWaitHasNothingLeftToChange() async throws {
        let (controller, player) = makeController(debounce: .seconds(30))
        defer { controller.stop() }
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)
        player.outcomes = [.held]
        player.tier = .metered
        controller.checkConnection()
        player.tier = .lowData
        controller.connectionDidChange()

        // The next check of the wait finds out, and no other is scheduled.
        player.pairs[.metered] = mainPair
        try await waitUntil("the wait ends") { !controller.isHeld }
        XCTAssertEqual(player.replans, [cellularPair])
        XCTAssertTrue(controller.hasPendingCheck)
    }

    func testAWaitEndsWithTheBufferItBeganWith() {
        let hold = PlaybackConnectionHold(bufferedEnd: 600)
        XCTAssertTrue(hold.lasts(playhead: 100, bufferedEnd: 600))
        XCTAssertTrue(hold.lasts(playhead: 580, bufferedEnd: 600))
        XCTAssertFalse(hold.lasts(playhead: 581, bufferedEnd: 600))
        XCTAssertFalse(hold.lasts(playhead: 578, bufferedEnd: 596), "less is left than when it began")
        XCTAssertFalse(hold.lasts(playhead: 581, bufferedEnd: 900), "a refilled buffer does not prolong it")
        XCTAssertFalse(hold.lasts(playhead: 700, bufferedEnd: 730), "a seek past it")
        XCTAssertTrue(hold.lasts(playhead: 50, bufferedEnd: 596), "a seek back within it")
        XCTAssertFalse(hold.lasts(playhead: 10, bufferedEnd: 40), "a seek back out of it")
        XCTAssertFalse(PlaybackConnectionHold(bufferedEnd: 15).lasts(playhead: 0, bufferedEnd: 15), "too little to wait for")
    }

    func testOnlyAPairThatAllowsNoMoreCountsAsLower() {
        XCTAssertTrue(cellularPair.isWithin(.auto))
        XCTAssertTrue(lowDataPair.isWithin(cellularPair))
        XCTAssertFalse(cellularPair.isWithin(lowDataPair))
        XCTAssertFalse(AppleQualityAxes.auto.isWithin(cellularPair))
        let small = AppleQualityAxes(resolution: "720p", bitrateKbps: 8_000), sharp = AppleQualityAxes(resolution: "1080p", bitrateKbps: 2_000)
        XCTAssertFalse(small.isWithin(sharp))
        XCTAssertFalse(sharp.isWithin(small))
        XCTAssertTrue(AppleQualityAxes(resolution: "720p", bitrateKbps: 0).isWithin(AppleQualityAxes(resolution: "1080p", bitrateKbps: nil)))
    }

    func testWithNoSessionNothingIsReplanned() {
        let (controller, player) = makeController()
        player.tier = .metered
        controller.connectionDidChange()
        controller.checkConnection()
        XCTAssertFalse(controller.hasPendingCheck)
        XCTAssertTrue(player.replans.isEmpty)

        // A Watch Party stops the controller for its session.
        controller.sessionStarted(tier: .unmetered, keepsViewerPick: false)
        controller.stop()
        controller.checkConnection()
        XCTAssertTrue(player.replans.isEmpty)
    }
}
