import AVFoundation
import SwiftUI
import XCTest
@testable import Silo

/// Fails with `what` when it takes more than four seconds.
@MainActor
private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
    for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertTrue(condition(), "timed out: \(what)")
}

private func members(of value: SettingJSONValue?) throws -> [String: SettingJSONValue] {
    struct NotAnObject: Error {}
    guard case .object(let fields)? = value else { throw NotAnObject() }
    return fields
}

final class SubtitlePlacementTests: XCTestCase {
    private func json(_ appearance: SubtitleAppearance) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(appearance.jsonString.utf8)) as? [String: Any])
    }

    func testAPlaceSurvivesStorageAndAnUnsetHeightIsNeverWritten() throws {
        var appearance = SubtitleAppearance.default
        appearance.fontFamily = .serif
        appearance.position = .top
        XCTAssertNil(try json(appearance)["positionY"])
        XCTAssertNil(try json(appearance)["positionX"])

        appearance.placement.setHeight(33)
        appearance.placement.setShift(-7)
        let stored = SubtitleAppearance.decode(from: appearance.jsonString)
        XCTAssertEqual(stored.positionY, 33)
        XCTAssertEqual(stored.positionX, -7)
        XCTAssertEqual(stored.position, .top, "older apps and picture subtitles keep the place they had")

        var restyled = stored
        restyled.fontSize = .small
        XCTAssertEqual(SubtitleAppearance.decode(from: restyled.jsonString).placement, stored.placement)

        restyled.placement = .normal
        let reset = try json(restyled)
        XCTAssertEqual(reset["position"] as? String, "bottom")
        XCTAssertNil(reset["positionX"])
        XCTAssertNil(reset["positionY"])
        XCTAssertEqual(reset["fontSize"] as? String, "small")
        XCTAssertEqual(reset["fontFamily"] as? String, "serif")
    }

    // MARK: - Geometry

    private let pane = CGRect(x: 10, y: 40, width: 1000, height: 500)

    private func layout(
        height: Int?, shift: Int = 0, preset: SubtitlePositionPreset = .bottom, obstructionTop: CGFloat = .infinity,
        obstructionLeading: CGFloat = .infinity
    ) -> SubtitleStackLayout {
        SubtitleStackLayout(
            pane: SubtitlePane(rect: pane), textRect: CGRect(x: 0, y: 0, width: 1020, height: 560),
            placement: SubtitlePlacement(preset: preset, x: shift, y: height),
            obstructionTop: obstructionTop, obstructionLeading: obstructionLeading
        )
    }

    func testTheStackTouchesBothEndsOfThePane() {
        let low = layout(height: 0).arrange(primary: [60], secondary: [])
        XCTAssertEqual(low.primary[0].maxY, pane.maxY, accuracy: 0.01)
        let high = layout(height: 100).arrange(primary: [60], secondary: [])
        XCTAssertEqual(high.primary[0].minY, pane.minY, accuracy: 0.01)
    }

    func testTwoLanguagesMoveAsOneStackAndKeepTheirOrder() {
        for height in [0, 40, 100] {
            let both = layout(height: height).arrange(primary: [120], secondary: [50])
            XCTAssertEqual(both.secondary[0].maxY, both.primary[0].minY, accuracy: 0.01)
            XCTAssertGreaterThanOrEqual(both.secondary[0].minY, pane.minY - 0.01)
            XCTAssertLessThanOrEqual(both.primary[0].maxY, pane.maxY + 0.01)
        }
        // Between primary lines the secondary keeps its distance.
        let alone = layout(height: 0).arrange(primary: [], secondary: [50])
        XCTAssertEqual(alone.secondary[0].maxY, pane.maxY - 560 * SubtitleStackLayout.languageSpacing, accuracy: 0.01)
    }

    /// Text placed at the top has its second language underneath, and keeps it
    /// there wherever it moves.
    func testTheSecondLanguageStaysBelowTextThatStartedAtTheTop() {
        for height in [nil, 0, 40, 100] {
            let both = layout(height: height, shift: 3, preset: .top).arrange(primary: [120], secondary: [50])
            XCTAssertEqual(both.secondary[0].minY, both.primary[0].maxY, accuracy: 0.01, "\(String(describing: height))")
            XCTAssertGreaterThanOrEqual(both.primary[0].minY, pane.minY - 0.01)
            XCTAssertLessThanOrEqual(both.secondary[0].maxY, pane.maxY + 0.01)
        }
        let short = layout(height: 100, preset: .top).arrange(primary: [20], secondary: [50])
        XCTAssertEqual(short.secondary[0].minY, pane.minY + 560 * SubtitleStackLayout.languageSpacing, accuracy: 0.01)
    }

    /// Shifted text wraps into a taller stack, which has less room than its
    /// preset assumed.
    func testATallStackMovedOnlySidewaysStaysInThePane() {
        for preset in SubtitlePositionPreset.allCases {
            let tall = layout(height: nil, shift: 20, preset: preset).arrange(primary: [498], secondary: [])
            XCTAssertGreaterThanOrEqual(tall.primary[0].minY, pane.minY - 0.01, "\(preset)")
            XCTAssertLessThanOrEqual(tall.primary[0].maxY, pane.maxY + 0.01, "\(preset)")
        }
    }

    func testAStackTallerThanThePaneIsCutToIt() {
        let tall = layout(height: 30).arrange(primary: [400], secondary: [300])
        XCTAssertEqual(tall.secondary[0].minY, pane.minY, accuracy: 0.01)
        XCTAssertEqual(tall.primary[0].maxY, pane.maxY, accuracy: 0.01)
        XCTAssertEqual(tall.primary[0].height, 400, accuracy: 0.01)
        let taller = layout(height: 30).arrange(primary: [900], secondary: [])
        XCTAssertEqual(taller.primary[0].height, pane.height, accuracy: 0.01)
    }

    func testControlsLiftLowTextOnlyWhileTheyShow() {
        let lifted = layout(height: 0, obstructionTop: 400).arrange(primary: [60], secondary: [])
        XCTAssertEqual(lifted.primary[0].maxY, 400, accuracy: 0.01)
        XCTAssertEqual(lifted.unobstructedTop, pane.maxY - 60, accuracy: 0.01)
        let high = layout(height: 90, obstructionTop: 400).arrange(primary: [60], secondary: [])
        XCTAssertEqual(high, layout(height: 90).arrange(primary: [60], secondary: []))
    }

    func testAShiftedLineStaysInsideThePane() {
        for shift in SubtitlePlacement.xRange {
            let line = layout(height: 10, shift: shift).lineSpan
            XCTAssertEqual(line.center, pane.midX + CGFloat(shift) * 10, accuracy: 0.01)
            XCTAssertGreaterThanOrEqual(line.center - line.width / 2, pane.minX)
            XCTAssertLessThanOrEqual(line.center + line.width / 2, pane.maxX)
        }
        let besideMenu = layout(height: 10, shift: 20, obstructionLeading: 600).lineSpan
        XCTAssertLessThanOrEqual(besideMenu.center + besideMenu.width / 2, 600.01)
    }

    /// The first move starts where the text already is.
    func testAPresetsPlaceConvertsToTheHeightThatDrawsItThere() {
        for preset in SubtitlePositionPreset.allCases {
            let before = layout(height: nil, preset: preset).arrange(primary: [60], secondary: [])
            let height = SubtitlePane(rect: pane).height(top: before.unobstructedTop, stackHeight: before.height)
            let after = layout(height: height).arrange(primary: [60], secondary: [])
            XCTAssertEqual(after.primary[0].minY, before.primary[0].minY, accuracy: 0.01 * 440 / 2 + 0.01, "\(preset)")
        }
    }

    /// The settings preview is narrow on a television, where the sample only
    /// just fits on one line.
    @MainActor
    func testChoosingAHeightDoesNotRewrapTheSample() throws {
        var appearance = SubtitleAppearance.default
        let normal = try sampleRows(appearance)
        appearance.positionY = 9
        XCTAssertEqual(CGFloat(try sampleRows(appearance).count), CGFloat(normal.count), accuracy: 2)
    }

    /// The first step in Settings goes on from where the preview shows a preset.
    @MainActor
    func testTheFirstStepFromAPresetMovesTheSampleOneStep() throws {
        for preset in SubtitlePositionPreset.allCases {
            var appearance = SubtitleAppearance.default
            appearance.position = preset
            let measurement = SubtitleStackMeasurement()
            let start = try sampleRows(appearance, measurement: measurement)
            let height = try XCTUnwrap(measurement.current?.height)
            appearance.positionY = height + 5
            let up = try sampleRows(appearance)
            appearance.positionY = height - 5
            let down = try sampleRows(appearance)
            // Five hundredths of the room above and below the sample.
            let distance = CGFloat(230 - 16 - start.count) * 0.05
            XCTAssertEqual(CGFloat(start.lowerBound - up.lowerBound), distance, accuracy: 3, "\(preset)")
            XCTAssertEqual(CGFloat(down.lowerBound - start.lowerBound), distance, accuracy: 3, "\(preset)")
        }
    }

    /// The rows of the preview's picture the sample is drawn on.
    @MainActor
    private func sampleRows(
        _ appearance: SubtitleAppearance, measurement: SubtitleStackMeasurement? = nil
    ) throws -> ClosedRange<Int> {
        let renderer = ImageRenderer(content: SubtitleAppearancePreview(
            appearance: appearance, height: 230, showsBackdrop: false, measurement: measurement
        ).frame(width: 390))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let rows = (0..<image.height).filter { row in
            (0..<image.width).contains { pixels[(row * image.width + $0) * 4 + 3] > 40 }
        }
        return try XCTUnwrap(rows.first)...XCTUnwrap(rows.last)
    }

    #if !os(macOS)
    func testTheScreensInsetsCountOnlyWhereTheyReachThePicture() {
        let insets = EdgeInsets(top: 0, leading: 60, bottom: 21, trailing: 0)
        let size = CGSize(width: 800, height: 400)
        typealias Layout = PlayerSurfaceLayout<EmptyView, EmptyView>
        let full = Layout.coveredInsets(of: CGRect(origin: .zero, size: size), in: size, insets: insets)
        XCTAssertEqual(full, EdgeInsets(top: 0, leading: 60, bottom: 21, trailing: 60))
        let clear = Layout.coveredInsets(of: CGRect(x: 60, y: 0, width: 680, height: 200), in: size, insets: insets)
        XCTAssertEqual(clear, EdgeInsets())
    }
    #endif
}

@MainActor
final class SubtitleMoveSessionTests: XCTestCase {
    private static let refusal = SettingsAPIError.invalidValue(message: "refused")

    private func movableHarness() async throws -> PlayerSettingsHarness {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.subtitlePositionRevision
        await harness.settings.refreshFromServer()
        harness.transport.reset()
        return harness
    }

    private func record(top: CGFloat, height: CGFloat, on session: SubtitleMoveSession) {
        session.measurement.record(.init(
            pane: SubtitlePane(rect: CGRect(x: 0, y: 0, width: 1000, height: 500)), stackHeight: height, top: top
        ))
    }

    func testMovingIsOfferedOnlyOnceTheServerIsKnownToStoreIt() async throws {
        let harness = try PlayerSettingsHarness()
        XCTAssertFalse(harness.settings.offersSubtitlePosition)
        harness.transport.revision = SettingKey.subtitlePositionRevision - 1
        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.settings.offersSubtitlePosition)
        harness.transport.revision = SettingKey.subtitlePositionRevision
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.offersSubtitlePosition)
    }

    func testAnOlderServerNeverReceivesAPlaceEvenFromAQueuedWrite() async throws {
        let harness = try PlayerSettingsHarness()
        var appearance = SubtitleAppearance.default
        appearance.placement.setHeight(70)
        appearance.placement.setShift(5)
        // Queued before the revision is known.
        harness.settings.stageSubtitleAppearance(appearance)
        harness.transport.revision = SettingKey.subtitlePositionRevision - 1
        await harness.settings.refreshFromServer()
        await harness.settings.flushPendingDeviceSettings()

        let write = try XCTUnwrap(harness.transport.writesByKey()[.playbackSubtitleAppearance]).value
        let fields = try members(of: write)
        XCTAssertNil(fields["positionX"])
        XCTAssertNil(fields["positionY"])
        XCTAssertEqual(fields["position"], .string("bottom"))
    }

    /// A place stored elsewhere survives a style change made before this
    /// device knows what its server stores.
    func testAStyleChangeMadeBeforeTheServerAnswersKeepsTheStoredPlace() async throws {
        let harness = try PlayerSettingsHarness()
        var stored = SubtitleAppearance.default
        stored.placement.setHeight(70)
        stored.placement.setShift(5)
        harness.settings.stageSubtitleAppearance(stored)
        var restyled = harness.settings.subtitleAppearance
        restyled.fontSize = .small
        harness.settings.stageSubtitleAppearance(restyled)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.transport.writes().isEmpty, "nothing is guessed before the server is known")
        XCTAssertFalse(harness.settings.offersSubtitlePosition)

        harness.transport.revision = SettingKey.subtitlePositionRevision
        await harness.settings.refreshFromServer()
        await harness.settings.flushPendingDeviceSettings()
        let write = try XCTUnwrap(harness.transport.writesByKey()[.playbackSubtitleAppearance]).value
        let fields = try members(of: write)
        XCTAssertEqual(fields["positionX"], .int(5))
        XCTAssertEqual(fields["positionY"], .int(70))
        XCTAssertEqual(fields["fontSize"], .string("small"))
    }

    /// Reset pressed while an earlier move is still being saved is what stays.
    func testResetWinsOverAMoveStillBeingSaved() async throws {
        let harness = try await movableHarness()
        await harness.transport.writeGate.block()
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .top, x: 4, y: 60))
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        harness.settings.stageSubtitlePlacement(.normal)
        await harness.transport.writeGate.release()
        await flush.value
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.settings.subtitleAppearance.placement, .normal)
        guard case .object(let last)? = harness.transport.writes().last?.value else { return XCTFail("no write") }
        XCTAssertNil(last["positionX"])
        XCTAssertNil(last["positionY"])
        XCTAssertEqual(last["position"], .string("bottom"))
    }

    func testOpeningTheModeStoresNothingAndTheFirstMoveStartsWhereTheTextIs() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        record(top: 410, height: 50, on: session)
        session.endDrag()
        XCTAssertNil(harness.settings.subtitleAppearance.positionY)

        session.move(.right)
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .bottom, x: 1, y: nil), "sideways keeps the height unset")
        session.move(.up)
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .bottom, x: 1, y: 10))
        session.reset()
        XCTAssertEqual(session.placement, .normal)
    }

    func testMovesStopAtTheEdges() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .top, x: 20, y: 100))
        session.move(.up)
        session.move(.right)
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .top, x: 20, y: 100))
        XCTAssertFalse(session.canMove(.up))
        XCTAssertTrue(session.canMove(.down))
    }

    func testADragFollowsTheFingerAndSnapsToTheMiddle() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        record(top: 450, height: 50, on: session)
        session.drag(by: CGSize(width: 100, height: -1))
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .bottom, x: 10, y: nil))
        session.drag(by: CGSize(width: 100, height: -225))
        XCTAssertEqual(session.placement.x, 10)
        XCTAssertEqual(session.placement.y, 50)
        // The same drag goes on from where it began, not from the last event.
        record(top: 225, height: 50, on: session)
        session.drag(by: CGSize(width: 20, height: -225))
        XCTAssertEqual(session.placement.x, 0)
        XCTAssertEqual(session.placement.y, 50)
        session.endDrag()
        session.drag(by: CGSize(width: -900, height: 900))
        XCTAssertEqual(session.placement.x, -20)
        XCTAssertEqual(session.placement.y, 0)
    }

    func testADragThatDoesNotMoveSidewaysLeavesTheShiftAlone() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        record(top: 450, height: 50, on: session)
        session.drag(by: CGSize(width: 5, height: -5))
        session.endDrag()
        XCTAssertEqual(session.placement, .normal)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.transport.writes().isEmpty, "a twitch stores nothing")

        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 2, y: nil))
        session.drag(by: CGSize(width: 3, height: -225))
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .bottom, x: 2, y: 50))
    }

    /// Shifted text may wrap, which changes the stack's height under the
    /// finger, and no finger moves along a perfect line.
    func testASidewaysDragLeavesTheHeightAlone() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .top, x: 1, y: nil))
        record(top: 40, height: 50, on: session)
        session.drag(by: CGSize(width: 100, height: 0))
        record(top: 40, height: 100, on: session)
        session.drag(by: CGSize(width: 180, height: 0))
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .top, x: 19, y: nil))
        session.drag(by: CGSize(width: 180, height: 6))
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .top, x: 19, y: nil))
        session.endDrag()

        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .top, x: 0, y: 50))
        record(top: 225, height: 50, on: session)
        session.drag(by: CGSize(width: 100, height: 0))
        record(top: 200, height: 100, on: session)
        session.drag(by: CGSize(width: 180, height: 0))
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .top, x: 18, y: 50))
    }

    /// The queue waits for a pause, which leaving the mode does not.
    func testDoneLeavingThePlayerAndTheBackgroundSaveAMoveAtOnce() async throws {
        let harness = try PlayerSettingsHarness()
        let transport = harness.transport
        transport.revision = SettingKey.subtitlePositionRevision
        let settings = PlayerSettings(
            defaults: harness.defaults, flusher: PlayerSettingsFlusher(
                transport: transport, debounce: .seconds(600), flushesOnBackground: true
            )
        )
        await settings.refreshFromServer()
        var leaving: [(String, @MainActor (PlayerViewModel) -> Void)] = [
            ("Done", { $0.endMovingSubtitles() }),
            ("an interruption", { $0.endMovingSubtitles(returnsToMenu: false) }),
            ("closing", { $0.cleanup() }),
        ]
        #if canImport(UIKit)
        leaving.append(("the background", { _ in
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        }))
        #endif
        for (way, leave) in leaving {
            let player = PlayerViewModel(settings: settings)
            defer { player.cleanup() }
            player.isLoading = false
            player.selectedSubtitleId = 1
            transport.reset()
            player.beginMovingSubtitles()
            try XCTUnwrap(player.subtitleMove, way).move(.right)
            XCTAssertTrue(transport.writes().isEmpty, way)
            leave(player)
            try await waitUntil("\(way) saves the move") { !transport.writes().isEmpty }
            await settings.flushPendingDeviceSettings()
            XCTAssertEqual(transport.writes().count, 1, way)
        }
    }

    func testARefusedMoveGoesBackToTheLastStoredPlace() async throws {
        let harness = try await movableHarness()
        let stored = SubtitlePlacement(preset: .lowerThird, x: 3, y: 30)
        harness.settings.stageSubtitlePlacement(stored)
        await harness.settings.flushPendingDeviceSettings()

        harness.transport.failNextWrites(1, with: Self.refusal)
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .top, x: 3, y: 80))
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the refusal is handled") { harness.settings.subtitlePlacementFailures > 0 }
        XCTAssertEqual(harness.settings.subtitleAppearance.placement, stored)
        XCTAssertEqual(harness.settings.subtitlePlacementFailures, 1)
    }

    /// The move joins a style change on its way, so the server refuses both.
    func testARefusedMoveMadeRightAfterAStyleChangeGoesBack() async throws {
        let harness = try await movableHarness()
        await harness.transport.writeGate.block()
        var restyled = harness.settings.subtitleAppearance
        restyled.fontSize = .small
        harness.settings.stageSubtitleAppearance(restyled)
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 3, y: 80))
        harness.transport.failNextWrites(1, with: Self.refusal)
        await harness.transport.writeGate.release()
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the refusal is handled") { harness.settings.subtitlePlacementFailures > 0 }
        XCTAssertEqual(harness.settings.subtitleAppearance.placement, .normal)
    }

    /// Neither move was ever stored, so the text does not stop at the first.
    func testMovesRefusedOneAfterTheOtherGoBackToTheStoredPlace() async throws {
        let harness = try await movableHarness()
        harness.transport.failNextWrites(2, with: Self.refusal)
        await harness.transport.writeGate.block()
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 0, y: 60))
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 0, y: 90))
        await harness.transport.writeGate.release()
        await flush.value
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the refusal is handled") { harness.settings.subtitlePlacementFailures > 0 }
        XCTAssertEqual(harness.settings.subtitleAppearance.placement, .normal)
        harness.transport.reset()
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.transport.writes().isEmpty, "a refused move is not sent again")
    }

    /// Answers the next saves of the style in turn: true refuses one. Other
    /// settings are always stored.
    private func answerStyleSaves(refusing answers: [Bool], on harness: PlayerSettingsHarness) {
        var answers = answers
        harness.transport.refuseWrite = { write in
            guard write.key == .playbackSubtitleAppearance, !answers.isEmpty else { return nil }
            return answers.removeFirst() ? Self.refusal : nil
        }
    }

    /// Sends everything and lets the refusals reach the settings.
    private func settle(_ harness: PlayerSettingsHarness) async throws {
        await harness.settings.flushPendingDeviceSettings()
        try await Task.sleep(for: .milliseconds(100))
    }

    /// A move made while this device's first own style is still being sent.
    /// Refused alone it goes back to that style; with it, to the profile's.
    func testARefusedMoveGoesBackWhileTheDeviceStartsItsOwnStyle() async throws {
        for answers in [[false, true], [true, true]] {
            let harness = try await movableHarness()
            answerStyleSaves(refusing: answers, on: harness)
            await harness.transport.writeGate.block()
            let turningOn = Task { await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(true) }
            await harness.transport.writeGate.waitUntilEntered()
            harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 0, y: 60))
            await harness.transport.writeGate.release()
            await turningOn.value
            try await settle(harness)
            XCTAssertEqual(harness.settings.subtitleAppearance.placement, .normal, "\(answers)")
            XCTAssertEqual(harness.settings.subtitlePlacementFailures, 1, "\(answers)")
        }
    }

    /// An older app could keep only the brightness on this device. The next
    /// brightness or timing edit gives it a style of its own as well.
    func testARefusedMoveGoesBackWhileAnotherEditStartsTheDeviceStyle() async throws {
        let edits: [(String, (PlayerSettings) -> Void)] = [
            ("brightness", { $0.stageSubtitleBrightness(.default) }),
            ("timing", { $0.setSubtitleSyncMs(125) }),
        ]
        for (name, edit) in edits {
            for answers in [[false, true], [true, true]] {
                let harness = try PlayerSettingsHarness()
                harness.transport.revision = SettingKey.subtitlePositionRevision
                harness.transport.effective = [.init(
                    key: SettingKey.playbackSubtitleBrightness.rawValue, value: ["hdr": 60],
                    source: .scope(.profileDevice), scope: .profileDevice
                )]
                await harness.settings.refreshFromServer()
                XCTAssertTrue(harness.settings.subtitleUsesDeviceBrightnessOverride)
                XCTAssertFalse(harness.settings.subtitleUsesDeviceAppearanceOverride)
                answerStyleSaves(refusing: answers, on: harness)
                await harness.transport.writeGate.block()
                edit(harness.settings)
                let sending = Task { await harness.settings.flushPendingDeviceSettings() }
                await harness.transport.writeGate.waitUntilEntered()
                harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 0, y: 60))
                await harness.transport.writeGate.release()
                await sending.value
                try await settle(harness)
                XCTAssertEqual(harness.settings.subtitleAppearance.placement, .normal, "\(name) \(answers)")
                XCTAssertEqual(harness.settings.subtitlePlacementFailures, 1, "\(name) \(answers)")
            }
        }
    }

    /// A move for the profile, then the switch to this device's own style
    /// before the server answered. The profile's save goes out first.
    func testEachScopeGoesBackByItselfWhenTheDeviceStartsItsOwnStyle() async throws {
        let moved = SubtitlePlacement(preset: .bottom, x: 0, y: 60)
        for (answers, expected, failures) in [
            ([true, true], SubtitlePlacement.normal, 1),
            ([false, true], moved, 0),
            ([true, false], moved, 0),
        ] {
            let harness = try await movableHarness()
            answerStyleSaves(refusing: answers, on: harness)
            harness.settings.stageSubtitlePlacement(moved)
            await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(true)
            try await settle(harness)
            XCTAssertEqual(harness.settings.subtitleAppearance.placement, expected, "\(answers)")
            XCTAssertEqual(harness.settings.subtitlePlacementFailures, failures, "\(answers)")
        }
    }

    /// This device's move is refused after the viewer went back to the
    /// profile's style, which keeps its place and its own way back.
    func testAMoveRefusedAfterTheDeviceStyleWasTurnedOffLeavesTheProfileAlone() async throws {
        let harness = try await movableHarness()
        await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(true)
        try await settle(harness)
        answerStyleSaves(refusing: [true, true], on: harness)
        await harness.transport.writeGate.block()
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 0, y: 60))
        let sending = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        let turningOff = Task { await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(false) }
        for _ in 0..<100 where harness.settings.subtitleUsesDeviceOverride { await Task.yield() }
        await harness.transport.writeGate.release()
        await sending.value
        await turningOff.value
        try await settle(harness)
        XCTAssertFalse(harness.settings.subtitleUsesDeviceOverride)
        XCTAssertEqual(harness.settings.subtitleAppearance.placement, .normal)
        XCTAssertEqual(harness.settings.subtitlePlacementFailures, 0)

        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 0, y: 80))
        try await settle(harness)
        XCTAssertEqual(harness.settings.subtitleAppearance.placement, .normal)
        XCTAssertEqual(harness.settings.subtitlePlacementFailures, 1)
    }

    #if os(iOS)
    /// Repeated taps in one spot have to keep hitting the same arrow.
    func testTheArrowsStayPutWhileThePlaceChanges() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        for width in [370.0, 402, 720, 1000] {
            for textSize in [DynamicTypeSize.large, .xxxLarge, .accessibility5] {
                var places: Set<CGFloat> = []
                for (x, y) in [(nil, nil), (0, 0), (0, 50), (1, 50), (-1, 50), (0, 100), (1, 100), (20, 100)] as [(Int?, Int?)] {
                    harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: x, y: y))
                    places.insert(try leftArrow(of: session, width: width, textSize: textSize))
                }
                XCTAssertEqual(places.count, 1, "\(width) \(textSize): \(places.sorted())")
            }
        }
    }

    /// Where the drawn left arrow starts: the first white in the bar's top
    /// row, which begins with the arrows in every layout.
    private func leftArrow(of session: SubtitleMoveSession, width: CGFloat, textSize: DynamicTypeSize) throws -> CGFloat {
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 400))
        window.rootViewController = UIHostingController(rootView: SubtitleMoveBar(session: session, onDone: {})
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(.black)
            .ignoresSafeArea()
            .environment(\.dynamicTypeSize, textSize))
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        // Ten points of padding, then arrows 44 points high.
        let row = CGRect(x: 0, y: 14, width: width, height: 36)
        let image = UIGraphicsImageRenderer(bounds: row, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        var pixels = [UInt8](repeating: 0, count: Int(row.width * row.height))
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: Int(row.width), height: Int(row.height), bitsPerComponent: 8,
            bytesPerRow: Int(row.width), space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(try XCTUnwrap(image.cgImage), in: CGRect(origin: .zero, size: row.size))
        let column = (0..<Int(row.width)).first { x in
            (0..<Int(row.height)).contains { pixels[$0 * Int(row.width) + x] > 200 }
        }
        return CGFloat(try XCTUnwrap(column, "the bar draws its arrows"))
    }
    #endif

    /// The style change is made before the settings heard of the refusal, so
    /// it still carries the refused place. That place is never the way back.
    func testAStyleChangeRightAfterARefusedMoveDoesNotKeepIt() async throws {
        let harness = try await movableHarness()
        answerStyleSaves(refusing: [true, true], on: harness)
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 0, y: 60))
        var restyled = harness.settings.subtitleAppearance
        restyled.fontSize = .small
        await harness.settings.flushPendingDeviceSettings()
        harness.settings.stageSubtitleAppearance(restyled)
        try await settle(harness)
        XCTAssertEqual(harness.settings.subtitleAppearance.placement, .normal)
    }

    func testAMoveIsStillSavedForTheProfileWhenTheDeviceStartsItsOwnStyle() async throws {
        let harness = try await movableHarness()
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 0, y: 60))
        await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(true)
        let writes = harness.transport.writes().filter { $0.key == .playbackSubtitleAppearance }
        XCTAssertEqual(Set(writes.map(\.scope)), [.profile, .profileDevice])
        for write in writes {
            let fields = try members(of: write.value)
            XCTAssertEqual(fields["positionY"], .int(60))
        }
    }

    /// The presets are gone, so text one of them left at the top would
    /// otherwise stay there on a server that stores no free place.
    func testAnOlderServerOffersOnlyTheWayBackToTheBottom() async throws {
        let harness = try PlayerSettingsHarness()
        XCTAssertFalse(harness.settings.offersOnlySubtitlePositionReset)
        var top = SubtitleAppearance.default
        top.position = .top
        harness.settings.stageSubtitleAppearance(top)
        XCTAssertTrue(harness.settings.offersOnlySubtitlePositionReset, "also while the server is unknown")

        harness.transport.revision = SettingKey.subtitlePositionRevision - 1
        await harness.settings.refreshFromServer()
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.settings.offersOnlySubtitlePositionReset)
        harness.transport.reset()
        harness.settings.stageSubtitlePlacement(.normal)
        await harness.settings.flushPendingDeviceSettings()
        let fields = try members(of: harness.transport.writes().last?.value)
        XCTAssertEqual(fields["position"], .string("bottom"))
        XCTAssertNil(fields["positionX"])
        XCTAssertNil(fields["positionY"])
        XCTAssertFalse(harness.settings.offersOnlySubtitlePositionReset)
    }

    /// A second language keeps clear of a main track that cannot move, so
    /// there is nothing to move.
    func testATrackWithItsOwnPlacesCannotBeMovedEvenWithASecondLanguage() async throws {
        let harness = try await movableHarness()
        let player = PlayerViewModel(settings: harness.settings)
        defer { player.cleanup() }
        XCTAssertEqual(player.subtitleMoveAvailability, .hidden, "subtitles are off")
        for (codec, expected) in [
            ("subrip", SubtitleMoveAvailability.available), ("mov_text", .available), ("eia_608", .available),
            ("dvb_teletext", .fixedTrack), ("hdmv_pgs_subtitle", .fixedTrack),
        ] {
            player.subtitleTracks = [PlayerTrack(
                trackId: 7, kind: .sub, title: nil, lang: "en", codec: codec, audioChannelCount: nil, bitrate: nil,
                isDefault: false, isForced: false, isHearingImpaired: false, isExternal: false, isSelected: true,
                ffIndex: 7, srcId: nil
            )]
            player.selectedSubtitleId = 7
            player.selectedSecondarySubtitleId = nil
            XCTAssertEqual(player.subtitleMoveAvailability, expected, codec)
            player.selectedSecondarySubtitleId = 8
            XCTAssertEqual(player.subtitleMoveAvailability, expected, codec)
        }
    }

    #if os(iOS) || os(tvOS)
    /// Every Apple TV sends its sound over HDMI, and a phone may send only
    /// its sound to a speaker over AirPlay. Both still draw the subtitles.
    func testOnlyAPictureOnAnotherDeviceStopsAMove() async throws {
        final class AirPlayVideo: AVPlayer { override var isExternalPlaybackActive: Bool { true } }
        let harness = try await movableHarness()
        let player = PlayerViewModel(settings: harness.settings)
        defer { player.cleanup() }
        player.isLoading = false
        player.selectedSubtitleId = 1
        func play(_ native: AVPlayer, over port: AVAudioSession.Port) {
            player.aetherPlaybackController.applyExternalPlayback(
                output: AetherSyncOutput(player: native, ports: [port]), hasPlayer: true, routeIsActive: true
            )
        }
        play(AVPlayer(), over: .HDMI)
        XCTAssertEqual(player.subtitleMoveAvailability, .available)
        player.beginMovingSubtitles()
        XCTAssertNotNil(player.subtitleMove)
        play(AVPlayer(), over: .airPlay)
        XCTAssertTrue(player.canKeepMovingSubtitles, "only the sound moved")
        play(AirPlayVideo(), over: .airPlay)
        XCTAssertFalse(player.canKeepMovingSubtitles)
        XCTAssertEqual(player.subtitleMoveAvailability, .fixedOutput)
        play(AVPlayer(), over: .airPlay)
        XCTAssertEqual(player.subtitleMoveAvailability, .available, "the picture is back")
    }
    #endif

    func testThePlaceIsNamedInTheLanguagesDigits() {
        let arabic = Locale(identifier: "ar")
        let label = AppLanguage.string(SubtitlePlacement(preset: .bottom, x: -12, y: 34).label, locale: arabic)
        XCTAssertTrue(label.contains(LocaleFormat.integer(34, locale: arabic)), label)
        XCTAssertTrue(label.contains(LocaleFormat.integer(12, locale: arabic)), label)
    }

    func testARefusalSparesANewerMove() async throws {
        let harness = try await movableHarness()
        let newer = SubtitlePlacement(preset: .top, x: 0, y: 90)
        harness.transport.failNextWrites(1, with: Self.refusal)
        await harness.transport.writeGate.block()
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .top, x: 0, y: 60))
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        harness.settings.stageSubtitlePlacement(newer)
        await harness.transport.writeGate.release()
        await flush.value
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the refusal is reported") { harness.settings.rejectedDeviceSettingChange }
        XCTAssertEqual(harness.settings.subtitleAppearance.placement, newer)
        XCTAssertEqual(harness.settings.subtitlePlacementFailures, 0)
    }

    /// The next step is sideways and comes before the settings heard that the
    /// height was refused.
    func testASidewaysStepDoesNotKeepARefusedHeight() async throws {
        let harness = try await movableHarness()
        harness.transport.failNextWrites(1, with: Self.refusal)
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 0, y: 60))
        // Holds the main actor while the queue sends the move by itself.
        let deadline = Date.now.addingTimeInterval(5)
        while harness.transport.writes().isEmpty, .now < deadline { usleep(10_000) }
        usleep(200_000)
        XCTAssertEqual(harness.settings.subtitleAppearance.placement.y, 60, "the refusal is not handled yet")

        harness.settings.updateSubtitlePlacement { $0.setShift(5) }
        XCTAssertNil(harness.settings.subtitleAppearance.placement.y)
        XCTAssertEqual(harness.settings.subtitleAppearance.placement.shift, 5)
    }

    /// A move is refused while a newer one waits, and the viewer then drops
    /// the newer one, which could not be sent, for the server's place.
    func testADiscardedMoveTakesAnEarlierRefusalWithIt() async throws {
        let harness = try PlayerSettingsHarness(retryPolicy: .init(maximumAutomaticRetries: 0))
        harness.transport.revision = SettingKey.subtitlePositionRevision
        await harness.settings.refreshFromServer()
        var answers = [Self.refusal, .transport(description: "offline")]
        harness.transport.refuseWrite = { _ in answers.isEmpty ? nil : answers.removeFirst() }
        await harness.transport.writeGate.block()
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 0, y: 60))
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 0, y: 90))
        await harness.transport.writeGate.release()
        await flush.value
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the newer move is held") { !harness.settings.heldDeviceSettingKeys.isEmpty }

        var elsewhere = SubtitleAppearance.default
        elsewhere.placement.setHeight(30)
        harness.transport.effective = [.init(
            key: SettingKey.playbackSubtitleAppearance.rawValue, value: try .encoding(elsewhere),
            source: .scope(.profile), scope: .profile
        )]
        let discarded = await harness.settings.discardHeldDeviceSettingChanges()
        XCTAssertTrue(discarded)
        await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(true)
        XCTAssertEqual(harness.settings.subtitleAppearance.placement.y, 30)
        XCTAssertEqual(harness.settings.subtitlePlacementFailures, 0)
    }

    /// Older remotes still send presets, which replace the viewer's place.
    func testAPresetFromARemoteClearsTheViewersPlace() async throws {
        let harness = try await movableHarness()
        let player = PlayerViewModel(settings: harness.settings)
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .bottom, x: 5, y: 60))
        player.setSubtitlePosition(.top)
        XCTAssertEqual(harness.settings.subtitleAppearance.placement, SubtitlePlacement(preset: .top, x: nil, y: nil))
    }

    func testControlsShownDuringAMoveHideAgainWhenItIsInterrupted() async throws {
        let harness = try await movableHarness()
        let player = PlayerViewModel(settings: harness.settings)
        defer { player.cleanup() }
        player.autoHideDelay = .milliseconds(20)
        player.isLoading = false
        player.isPlaying = true
        player.selectedSubtitleId = 1
        player.beginMovingSubtitles()
        player.pinControlsVisible()
        player.endMovingSubtitles(returnsToMenu: false)
        try await waitUntil("the controls hide") { !player.showControls }
    }

    #if !os(tvOS)
    /// The second tap of a double tap on Done lands on the player.
    func testASecondTapOnDoneKeepsTheControls() async throws {
        let harness = try await movableHarness()
        let player = PlayerViewModel(settings: harness.settings)
        defer { player.cleanup() }
        player.isLoading = false
        player.selectedSubtitleId = 1
        player.beginMovingSubtitles()
        XCTAssertNotNil(player.subtitleMove)

        player.endMovingSubtitles()
        try await waitUntil("the controls are back") { player.showControls }
        player.toggleControls()
        XCTAssertTrue(player.showControls)
    }
    #endif

    func testAMoveOnADeviceWithItsOwnStyleStaysOnThisDevice() async throws {
        let harness = try await movableHarness()
        await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(true)
        harness.transport.reset()
        harness.settings.stageSubtitlePlacement(SubtitlePlacement(preset: .top, x: 0, y: 90))
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.writes().filter { $0.key == .playbackSubtitleAppearance }.map(\.scope), [.profileDevice])
    }
}

#if !os(macOS)
@MainActor
final class SubtitleMoveKeyViewTests: XCTestCase {
    func testTheRemoteAndKeyboardMapToMovesAndDone() {
        XCTAssertEqual(SubtitleMoveKeyUIView.input(for: UIPress.PressType.leftArrow), .move(.left))
        XCTAssertEqual(SubtitleMoveKeyUIView.input(for: UIPress.PressType.select), .done)
        XCTAssertNil(SubtitleMoveKeyUIView.input(for: UIPress.PressType.playPause), "Play/Pause keeps working")
        XCTAssertNil(SubtitleMoveKeyUIView.input(for: UIPress.PressType.menu), "the player's exit command ends the mode")
        XCTAssertEqual(SubtitleMoveKeyUIView.input(for: UIKeyboardHIDUsage.keyboardUpArrow), .move(.up))
        XCTAssertEqual(SubtitleMoveKeyUIView.input(for: UIKeyboardHIDUsage.keyboardEscape), .done)
        XCTAssertEqual(SubtitleMoveKeyUIView.input(for: UIKeyboardHIDUsage.keyboardSpacebar), .ignored)
    }

    func testHoldingAnArrowRepeatsUntilItIsReleased() async throws {
        let view = SubtitleMoveKeyUIView()
        var moves = 0
        view.onMove = { direction in
            XCTAssertEqual(direction, .up)
            moves += 1
        }
        view.hold(.up)
        XCTAssertEqual(moves, 1, "a press moves at once")
        try await waitUntil("the arrow repeats") { moves >= 3 }
        view.release()
        let released = moves
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(moves, released)
    }
}
#endif
