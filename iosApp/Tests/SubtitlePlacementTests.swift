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

private extension SubtitlePlacement {
    init(preset: SubtitlePositionPreset, x: Int, y: Int?) {
        self.init(preset: preset, place: SubtitlePlace(x: x, y: y))
    }
}

private extension PlayerSettings {
    /// Moves subtitles to one place.
    @MainActor
    func move(x: Int = 0, y: Int? = nil) {
        updateSubtitlePlace { $0 = SubtitlePlace(x: x, y: y) }
    }
}

private func members(of value: SettingJSONValue?) throws -> [String: SettingJSONValue] {
    struct NotAnObject: Error {}
    guard case .object(let fields)? = value else { throw NotAnObject() }
    return fields
}

final class SubtitlePlacementTests: XCTestCase {
    func testAPlaceLeavesOutWhatIsNotSetAndNeverStoresAnEmptyObject() {
        XCTAssertEqual(SubtitlePlace(x: -7, y: 33).json, .object(["positionX": .int(-7), "positionY": .int(33)]))
        XCTAssertEqual(SubtitlePlace(x: 0, y: 0).json, .object(["positionY": .int(0)]))
        XCTAssertEqual(SubtitlePlace(x: 4).json, .object(["positionX": .int(4)]))
        XCTAssertEqual(SubtitlePlace().json, .null)
        for place in [SubtitlePlace(x: -7, y: 33), SubtitlePlace(x: 4), SubtitlePlace()] {
            XCTAssertEqual(SubtitlePlace(jsonString: place.jsonString), place)
        }
    }

    func testAMalformedStoredPlaceIsReadAsFarAsItMakesSense() {
        let cases: [(String?, SubtitlePlace)] = [
            (nil, SubtitlePlace()), ("null", SubtitlePlace()), ("{}", SubtitlePlace()), ("", SubtitlePlace()),
            ("\"top\"", SubtitlePlace()), ("[1]", SubtitlePlace()), ("7", SubtitlePlace()),
            (#"{"positionX":null,"positionY":null}"#, SubtitlePlace()),
            (#"{"positionX":"5","positionY":40}"#, SubtitlePlace(y: 40)),
            (#"{"positionX":5,"positionY":"high"}"#, SubtitlePlace(x: 5)),
            (#"{"positionX":5.0,"positionY":40.5}"#, SubtitlePlace(x: 5)),
            (#"{"positionX":-900,"positionY":1e300}"#, SubtitlePlace(x: -20)),
            (#"{"positionX":900,"positionY":900}"#, SubtitlePlace(x: 20, y: 100)),
            (#"{"positionY":-3,"other":1}"#, SubtitlePlace(y: 0)),
        ]
        for (stored, expected) in cases {
            XCTAssertEqual(SubtitlePlace(jsonString: stored), expected, stored ?? "nothing")
        }
    }

    /// The numbers every client has to match: the frame's sides, and the top
    /// of a stack 100 points high at 0, 50 and 100.
    func testMovedTextReachesTheScreensEdgesInEveryShape() {
        let overscan = SubtitleInsets(safe: EdgeInsets(top: 54, leading: 96, bottom: 54, trailing: 96))
        for (width, height, insets, x, frameWidth, tops) in [
            (1920, 1080, SubtitleInsets(), 0, 1920, [980, 490, 0]),
            (3440, 1240, SubtitleInsets(), 617.8, 2204.4, [1140, 570, 0]),
            (390, 844, SubtitleInsets(), 0, 390, [744, 372, 0]),
            (1024, 768, SubtitleInsets(), 0, 1024, [668, 334, 0]),
            (768, 1024, SubtitleInsets(), 0, 768, [924, 462, 0]),
            (1920, 1080, overscan, 96, 1728, [980, 490, 0]),
        ] as [(CGFloat, CGFloat, SubtitleInsets, CGFloat, CGFloat, [CGFloat])] {
            let pane = SubtitlePane(player: CGSize(width: width, height: height), insets: insets)
            XCTAssertEqual(pane.frame.minX, x, accuracy: 0.05)
            XCTAssertEqual(pane.frame.width, frameWidth, accuracy: 0.05)
            for (y, top) in zip([0, 50, 100], tops) {
                XCTAssertEqual(pane.top(height: y, stackHeight: 100), top, accuracy: 0.01, "\(width)x\(height) at \(y)")
                XCTAssertEqual(pane.height(top: top, stackHeight: 100), y)
            }
        }
    }

    func testTheHousingNarrowsTheFrameAndDoesNotLowerIt() {
        // The rectangle is fitted to the whole player first, then cut.
        let pane = SubtitlePane(player: CGSize(width: 1600, height: 900), insets: SubtitleInsets(
            safe: EdgeInsets(top: 10, leading: 60, bottom: 21, trailing: 50)
        ))
        XCTAssertEqual(pane.frame, CGRect(x: 60, y: 0, width: 1490, height: 900))
        XCTAssertEqual(pane.safe, CGRect(x: 60, y: 10, width: 1490, height: 869))
        // A title bar is not part of the picture.
        let window = SubtitlePane(player: CGSize(width: 1600, height: 900), insets: SubtitleInsets(
            safe: EdgeInsets(top: 52, leading: 0, bottom: 0, trailing: 0), top: 52
        ))
        XCTAssertEqual(window.top(height: 100, stackHeight: 100), 52)
        XCTAssertEqual(window.top(height: 0, stackHeight: 100), 800)
    }

    func testAStackAsHighAsTheScreenHasOnePlace() {
        let pane = SubtitlePane(player: CGSize(width: 844, height: 390))
        for height in [390, 500] as [CGFloat] {
            XCTAssertEqual(pane.travel(height), 0)
            for y in [0, 100] { XCTAssertEqual(pane.top(height: y, stackHeight: height), 0) }
        }
        // A preset stays clear of the home indicator. All of the text counts
        // when that leaves out some of it, so a step does not store a height.
        let covered = SubtitlePane(player: CGSize(width: 844, height: 390), insets: SubtitleInsets(
            safe: EdgeInsets(top: 0, leading: 0, bottom: 21, trailing: 0)
        ))
        let preset = SubtitleStackLayout(
            pane: covered, textRect: CGRect(x: 0, y: 0, width: 844, height: 390), placement: SubtitlePlacement(preset: .bottom)
        ).arrange(primary: [500], secondary: [])
        XCTAssertEqual(preset.primary[0].maxY, 369)
        XCTAssertNil(SubtitleStackMeasurement.Value(
            pane: covered, stackHeight: preset.movedHeight, top: preset.unobstructedTop
        ).stepped(up: false))
    }

    /// Presets are drawn where they were before subtitles could be moved.
    func testAPresetIgnoresTheFrame() {
        let player = CGRect(x: 0, y: 0, width: 390, height: 844)
        func bottom(_ placement: SubtitlePlacement) -> (maxY: CGFloat, line: (center: CGFloat, width: CGFloat)) {
            let layout = SubtitleStackLayout(pane: SubtitlePane(player: player.size), textRect: player, placement: placement)
            return (layout.arrange(primary: [40], secondary: []).primary[0].maxY, layout.lineSpan)
        }
        let preset = bottom(SubtitlePlacement(preset: .bottom))
        XCTAssertEqual(preset.maxY, 844 * 0.92, accuracy: 0.01)
        XCTAssertEqual(preset.line.width, 390 * 0.86, accuracy: 0.01)
        XCTAssertEqual(bottom(SubtitlePlacement(preset: .bottom, x: 3, y: nil)).maxY, preset.maxY, "sideways keeps the height")
        XCTAssertEqual(bottom(SubtitlePlacement(preset: .bottom, x: 0, y: 0)).maxY, 844, accuracy: 0.01)
    }

    // MARK: - Geometry

    private let pane = CGRect(x: 10, y: 40, width: 1000, height: 500)

    private func layout(
        height: Int?, shift: Int = 0, preset: SubtitlePositionPreset = .bottom, obstructionTop: CGFloat = .infinity,
        obstructionLeading: CGFloat = .infinity
    ) -> SubtitleStackLayout {
        SubtitleStackLayout(
            pane: SubtitlePane(preview: pane), textRect: CGRect(x: 0, y: 0, width: 1020, height: 560),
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
        for shift in SubtitlePlace.xRange {
            let line = layout(height: 10, shift: shift).lineSpan
            XCTAssertEqual(line.center, pane.midX + CGFloat(shift) * 10, accuracy: 0.01)
            XCTAssertGreaterThanOrEqual(line.center - line.width / 2, pane.minX)
            XCTAssertLessThanOrEqual(line.center + line.width / 2, pane.maxX)
        }
        let besideMenu = layout(height: 10, shift: 20, obstructionLeading: 600).lineSpan
        XCTAssertLessThanOrEqual(besideMenu.center + besideMenu.width / 2, 600.01)
    }

    /// Fit and Fill lay a preset out in areas of different widths. Moved text
    /// is measured in the frame, so the zoom does not wrap it anew.
    func testMovedTextWrapsAlikeInFitAndFill() {
        let player = CGSize(width: 844, height: 390)
        for shift in [0, 20] {
            let widths = [CGRect(x: 164, y: 0, width: 516, height: 390), CGRect(origin: .zero, size: player)].map {
                SubtitleStackLayout(
                    pane: SubtitlePane(player: player), textRect: $0,
                    placement: SubtitlePlacement(preset: .bottom, x: shift, y: 40)
                ).lineSpan.width
            }
            XCTAssertEqual(widths[0], widths[1], accuracy: 0.01, "shifted by \(shift)")
        }
    }

    /// A picker offers the height a preset already shows. Choosing it is not
    /// a move.
    func testChoosingTheHeightAPresetShowsIsNotAMove() throws {
        let measurement = SubtitleStackMeasurement()
        measurement.record(.init(pane: SubtitlePane(player: CGSize(width: 1920, height: 1080)), stackHeight: 80, top: 870))
        let shown = try XCTUnwrap(measurement.current).height
        let preset = SubtitlePlacement(preset: .bottom)
        XCTAssertNil(measurement.height(steppingTo: shown, from: preset))
        XCTAssertEqual(measurement.height(steppingTo: shown + 1, from: preset), shown + 1)
        XCTAssertEqual(measurement.height(steppingTo: 60, from: preset), 60, "a picker reaches any height")
        XCTAssertEqual(measurement.height(steppingTo: shown, from: SubtitlePlacement(preset: .bottom, x: 0, y: 60)), shown)
    }

    /// The first move starts where the text already is.
    func testAPresetsPlaceConvertsToTheHeightThatDrawsItThere() {
        for preset in SubtitlePositionPreset.allCases {
            let before = layout(height: nil, preset: preset).arrange(primary: [60], secondary: [])
            let height = SubtitlePane(preview: pane).height(top: before.unobstructedTop, stackHeight: before.movedHeight)
            let after = layout(height: height).arrange(primary: [60], secondary: [])
            XCTAssertEqual(after.primary[0].minY, before.primary[0].minY, accuracy: 0.01 * 440 / 2 + 0.01, "\(preset)")
        }
    }

    /// The numbers every client has to match.
    func testThePreviewStretchesHeightsAroundThePreset() {
        for (y, shown) in [(0, 0), (40, 45), (80, 90), (81, 90.5), (90, 95), (100, 100)] as [(Int, CGFloat)] {
            XCTAssertEqual(SubtitlePane.previewHeight(y, playerPreset: 80, previewPreset: 90), shown, accuracy: 0.001)
        }
        for (player, preview) in [(0, 90), (100, 90), (80, 0), (80, 100)] as [(Int, CGFloat)] {
            XCTAssertEqual(SubtitlePane.previewHeight(40, playerPreset: player, previewPreset: preview), 40)
        }
    }

    /// The settings preview is narrow on a television, where the sample only
    /// just fits on one line.
    @MainActor
    func testChoosingAHeightDoesNotRewrapTheSample() throws {
        let normal = try sampleRows(SubtitlePlacement(preset: .bottom))
        let moved = try sampleRows(SubtitlePlacement(preset: .bottom, x: 0, y: 9))
        XCTAssertEqual(CGFloat(moved.count), CGFloat(normal.count), accuracy: 2)
    }

    /// A film narrower than 16:9 wraps a preset's line where moved text does
    /// not. One zoomed in on a wider screen does the opposite. A step still moves the edge the
    /// preset is measured from by about one hundredth of the way.
    @MainActor
    func testTheFirstStepGoesItsWayWhenItWrapsTheLineAnew() throws {
        let phone = CGSize(width: 844, height: 390), ultrawide = CGSize(width: 1720, height: 620)
        for (name, words, player, film) in [
            ("4:3", 7, phone, CGRect(x: 162, y: 0, width: 520, height: 390)),
            ("zoomed in", 9, phone, CGRect(origin: .zero, size: phone)),
            ("ultrawide", 16, ultrawide, CGRect(origin: .zero, size: ultrawide)),
        ] {
            let line = Array(repeating: "MMMM", count: words).joined(separator: " ")
            func rows(_ placement: SubtitlePlacement, _ measurement: SubtitleStackMeasurement?) throws -> ClosedRange<Int> {
                try drawnRows(SubtitleStackLayout(
                    pane: SubtitlePane(player: player), textRect: film, placement: placement, measurement: measurement
                ) {
                    Text(verbatim: line).font(.system(size: 20, weight: .semibold)).multilineTextAlignment(.center)
                }.frame(width: player.width, height: player.height))
            }
            for preset in SubtitlePositionPreset.allCases {
                let placement = SubtitlePlacement(preset: preset)
                let measurement = SubtitleStackMeasurement()
                let before = try rows(placement, measurement)
                let shown = try XCTUnwrap(measurement.current).height
                for direction in [1, -1] {
                    let height = try XCTUnwrap(measurement.height(steppingTo: shown + direction, from: placement))
                    let after = try rows(SubtitlePlacement(preset: preset, x: 0, y: height), nil)
                    XCTAssertGreaterThan(abs(after.count - before.count), 15, "the line wraps anew, \(name)")
                    let edge = preset == .top ? \ClosedRange<Int>.lowerBound : \.upperBound
                    let moved = (before[keyPath: edge] - after[keyPath: edge]) * direction
                    XCTAssertGreaterThan(moved, 0, "\(name), \(preset), \(direction)")
                    XCTAssertLessThan(CGFloat(moved), player.height * 0.015 + 1, "\(name), \(preset), \(direction)")
                }
            }
        }
    }

    /// The rows of the preview's picture the sample is drawn on.
    @MainActor
    private func sampleRows(
        _ placement: SubtitlePlacement
    ) throws -> ClosedRange<Int> {
        try drawnRows(SubtitleAppearancePreview(
            appearance: .default, height: 230, showsBackdrop: false, placement: placement
        ).frame(width: 390))
    }

    @MainActor
    private func drawnRows(_ content: some View) throws -> ClosedRange<Int> {
        let renderer = ImageRenderer(content: content)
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
        // Above and below, moved text goes on to the screen's edges, or to the
        // fold with the controls under it.
        let inset = CGRect(x: 0, y: 59, width: 390, height: 726)
        let phone = CGSize(width: 390, height: 844)
        let around = Layout.subtitleInsets(of: inset, in: phone, insets: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0))
        XCTAssertEqual(around, SubtitleInsets(top: -59, bottom: -59))
        XCTAssertEqual(SubtitlePane(player: inset.size, insets: around).frame, CGRect(x: 0, y: -59, width: 390, height: 844))
        let folded = Layout.subtitleInsets(
            of: CGRect(x: 0, y: 59, width: 390, height: 300), in: phone, insets: EdgeInsets(), foldY: 418
        )
        XCTAssertEqual(folded, SubtitleInsets(top: -59, bottom: -59))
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
        harness.transport.revision = SettingKey.subtitlePlaceRevision
        await harness.settings.refreshFromServer()
        harness.transport.reset()
        return harness
    }

    private static func stored(_ place: SubtitlePlace) -> EffectiveSettingValue {
        .init(key: SettingKey.playerSubtitlePlace.rawValue, value: place.json,
              source: .scope(.profileDevice), scope: .profileDevice)
    }

    private func record(top: CGFloat, height: CGFloat, on session: SubtitleMoveSession) {
        session.measurement.record(.init(
            pane: SubtitlePane(preview: CGRect(x: 0, y: 0, width: 1000, height: 500)), stackHeight: height, top: top
        ))
    }

    func testMovingIsOfferedOnlyOnceTheServerIsKnownToStoreIt() async throws {
        let harness = try PlayerSettingsHarness()
        XCTAssertFalse(harness.settings.offersSubtitlePlace)
        harness.transport.revision = SettingKey.subtitlePlaceRevision - 1
        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.settings.offersSubtitlePlace)
        harness.transport.revision = SettingKey.subtitlePlaceRevision
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.offersSubtitlePlace)
    }

    func testOpeningTheModeStoresNothingAndTheFirstMoveStartsWhereTheTextIs() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        record(top: 410, height: 50, on: session)
        session.endDrag()
        XCTAssertFalse(harness.settings.subtitlePlace.isMoved)

        session.move(.right)
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .bottom, x: 1, y: nil), "sideways keeps the height unset")
        session.move(.up)
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .bottom, x: 1, y: 10))
        session.reset()
        XCTAssertFalse(session.placement.isMoved)
    }

    func testMovesStopAtTheEdges() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        harness.settings.move(x: 20, y: 100)
        record(top: 0, height: 50, on: session)
        session.move(.up)
        session.move(.right)
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(x: 20, y: 100))
        XCTAssertFalse(session.canMove(.up))
        XCTAssertTrue(session.canMove(.down))
    }

    /// Text higher than a preset has room for starts below the housing, and
    /// all of it would reach past the bottom.
    func testTheFirstStepOfTextReachingPastTheBottomGoesToTheBottom() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        session.measurement.record(.init(
            pane: SubtitlePane(player: CGSize(width: 390, height: 844)), stackHeight: 800, top: 59
        ))
        session.move(.down)
        XCTAssertFalse(harness.settings.subtitlePlace.isMoved, "nothing is farther out")
        XCTAssertNil(session.measurement.height(steppingTo: -1, from: session.placement))
        session.move(.up)
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(y: 0))
    }

    /// A drag and its first step start where the preset draws the text, on a
    /// screen of any shape, and a drag goes on to the screen's edges.
    func testTextMovesFromItsPresetToBothEdgesOfAnUprightScreen() async throws {
        let harness = try await movableHarness()
        for (player, insets) in [
            (CGSize(width: 390, height: 726), SubtitleInsets(top: -59, bottom: -59)), (CGSize(width: 768, height: 1024), SubtitleInsets()),
        ] {
            let pane = SubtitlePane(player: player, insets: insets)
            for preset in SubtitlePositionPreset.allCases {
                harness.settings.resetSubtitlePlace()
                let session = SubtitleMoveSession(settings: harness.settings)
                let drawn = SubtitleStackLayout(
                    pane: pane, textRect: SubtitlePane.widescreen(in: player), placement: SubtitlePlacement(preset: preset)
                ).arrange(primary: [60], secondary: [])
                session.measurement.record(.init(pane: pane, stackHeight: 60, top: drawn.unobstructedTop))
                for (direction, step) in [(SubtitleMoveSession.Direction.up, -1), (.down, 1)] as [(_, CGFloat)] {
                    harness.settings.resetSubtitlePlace()
                    session.move(direction)
                    let top = pane.top(height: try XCTUnwrap(session.placement.y), stackHeight: 60)
                    XCTAssertEqual(top, drawn.unobstructedTop + step * pane.travel(60) / 100, accuracy: pane.travel(60) / 200 + 0.01)
                }
                for (distance, edge) in [(CGFloat(2000), 0), (-2000, 100)] {
                    harness.settings.resetSubtitlePlace()
                    session.drag(by: CGSize(width: 0, height: distance))
                    session.endDrag()
                    XCTAssertEqual(session.placement.place, SubtitlePlace(y: edge), "\(preset)")
                }
            }
        }
    }

    /// The bar is on screen before the text has been measured.
    func testTheArrowsAreOfferedOnceTheTextIsMeasured() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        let asksAgain = expectation(description: "the arrows are drawn again")
        withObservationTracking {
            XCTAssertFalse(session.canMove(.up))
        } onChange: {
            asksAgain.fulfill()
        }
        record(top: 300, height: 50, on: session)
        await fulfillment(of: [asksAgain], timeout: 5)
        XCTAssertTrue(session.canMove(.up))
    }

    func testTextWithoutRoomKeepsItsStoredHeight() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        harness.settings.move(y: 40)
        record(top: 0, height: 500, on: session)
        XCTAssertFalse(session.canMove(.up))
        XCTAssertFalse(session.canMove(.down))
        session.move(.up)
        session.drag(by: CGSize(width: 100, height: -200))
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(x: 10, y: 40))
        XCTAssertNil(session.measurement.height(steppingTo: 41, from: session.placement))
    }

    /// Text dragged sideways wraps until it fills the room. Going on up or
    /// down then would store a height that says nothing.
    func testADragKeepsTheHeightOnceWrappedTextFillsTheRoom() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        harness.settings.move(y: 40)
        record(top: 270, height: 50, on: session)
        session.drag(by: CGSize(width: 100, height: 0))
        record(top: 0, height: 500, on: session)
        session.drag(by: CGSize(width: 150, height: -100))
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(x: 15, y: 40))
    }

    func testADragFollowsTheFingerAndSnapsToTheMiddle() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        record(top: 450, height: 50, on: session)
        session.drag(by: CGSize(width: 100, height: -1))
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .bottom, x: 10, y: nil))
        session.drag(by: CGSize(width: 100, height: -225))
        XCTAssertEqual(session.placement.shift, 10)
        XCTAssertEqual(session.placement.y, 50)
        // The same drag goes on from where it began, not from the last event.
        record(top: 225, height: 50, on: session)
        session.drag(by: CGSize(width: 20, height: -225))
        XCTAssertEqual(session.placement.shift, 0)
        XCTAssertEqual(session.placement.y, 50)
        session.endDrag()
        session.drag(by: CGSize(width: -900, height: 900))
        XCTAssertEqual(session.placement.shift, -20)
        XCTAssertEqual(session.placement.y, 0)
    }

    func testADragThatDoesNotMoveSidewaysLeavesTheShiftAlone() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        record(top: 450, height: 50, on: session)
        session.drag(by: CGSize(width: 5, height: -5))
        session.endDrag()
        XCTAssertFalse(session.placement.isMoved)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.transport.writes().isEmpty, "a twitch stores nothing")

        harness.settings.move(x: 2)
        session.drag(by: CGSize(width: 3, height: -225))
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .bottom, x: 2, y: 50))
    }

    /// Shifted text may wrap, which changes the stack's height under the
    /// finger, and no finger moves along a perfect line.
    func testASidewaysDragLeavesTheHeightAlone() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        harness.settings.move(x: 1)
        record(top: 40, height: 50, on: session)
        session.drag(by: CGSize(width: 100, height: 0))
        record(top: 40, height: 100, on: session)
        session.drag(by: CGSize(width: 180, height: 0))
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .bottom, x: 19, y: nil))
        session.drag(by: CGSize(width: 180, height: 6))
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .bottom, x: 19, y: nil))
        session.endDrag()

        harness.settings.move(y: 50)
        record(top: 225, height: 50, on: session)
        session.drag(by: CGSize(width: 100, height: 0))
        record(top: 200, height: 100, on: session)
        session.drag(by: CGSize(width: 180, height: 0))
        XCTAssertEqual(session.placement, SubtitlePlacement(preset: .bottom, x: 18, y: 50))
    }

    /// The queue waits for a pause, which leaving the mode does not.
    func testDoneLeavingThePlayerAndTheBackgroundSaveAMoveAtOnce() async throws {
        let harness = try PlayerSettingsHarness()
        let transport = harness.transport
        transport.revision = SettingKey.subtitlePlaceRevision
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

    // MARK: - Saving

    func testAMoveWritesOnlyThisDevicesPlace() async throws {
        let harness = try await movableHarness()
        harness.settings.move(y: 60)
        harness.settings.move(x: 5, y: 60)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.writes().map(\.key), [.playerSubtitlePlace])
        XCTAssertEqual(harness.transport.writes().first?.scope, .profileDevice)
        XCTAssertEqual(try members(of: harness.transport.writes().first?.value), ["positionX": .int(5), "positionY": .int(60)])
        XCTAssertEqual(harness.settings.subtitleAppearance, .default)

        harness.transport.reset()
        harness.settings.move()
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.transport.writes().isEmpty, "null is never stored")
        XCTAssertEqual(harness.transport.scopedDeletes(), [.init(key: .playerSubtitlePlace, scope: .profileDevice)])
    }

    func testAPlaceIsReadAndResetAlsoWhenAlreadyGone() async throws {
        let harness = try await movableHarness()
        harness.transport.effective = [Self.stored(SubtitlePlace(x: -4, y: 27))]
        await harness.settings.refreshFromServer()
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(x: -4, y: 27))

        harness.transport.effective = [Self.stored(SubtitlePlace())]
        harness.transport.failNextDeletes(1, with: .noValueAtScope)
        harness.settings.resetSubtitlePlace()
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertFalse(harness.settings.subtitlePlace.isMoved)
        XCTAssertFalse(harness.settings.rejectedDeviceSettingChange)
        XCTAssertEqual(harness.settings.subtitlePlaceFailures, 0)
        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.settings.subtitlePlace.isMoved, "null is not moved")
    }

    /// Reset pressed while an earlier move is still being saved is what stays.
    func testResetWinsOverAMoveStillBeingSaved() async throws {
        let harness = try await movableHarness()
        await harness.transport.writeGate.block()
        harness.settings.move(x: 4, y: 60)
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        harness.settings.resetSubtitlePlace()
        await harness.transport.writeGate.release()
        await flush.value
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertFalse(harness.settings.subtitlePlace.isMoved)
        XCTAssertEqual(harness.transport.deletes(), [.playerSubtitlePlace])
    }

    func testAPresetAndTheClearOfThePlaceAreOneRequest() async throws {
        for ownStyle in [false, true] {
            let harness = try await movableHarness()
            if ownStyle { await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(true) }
            harness.settings.move(x: 5, y: 60)
            await harness.settings.flushPendingDeviceSettings()
            harness.transport.reset()

            XCTAssertNil(harness.settings.chosenSubtitlePreset)
            // The preset the text already had counts as picked too.
            harness.settings.stageSubtitlePreset(.bottom)
            XCTAssertEqual(harness.settings.chosenSubtitlePreset, .bottom)
            await harness.settings.flushPendingDeviceSettings()
            let style = try SettingJSONValue.encoding(SubtitleAppearance.default)
            let place = SettingValueChange(key: .playerSubtitlePlace, scope: .profileDevice, value: nil)
            XCTAssertEqual(harness.transport.batches(), [ownStyle ? [
                .init(key: .playbackSubtitleAppearance, scope: .profileDevice, value: style), place,
            ] : [
                .init(key: .playbackSubtitleAppearance, scope: .profile, value: style),
                .init(key: .playbackSubtitleAppearance, scope: .profileDevice, value: nil), place,
            ]])
            XCTAssertTrue(harness.transport.writes().isEmpty)
            XCTAssertTrue(harness.transport.deletes().isEmpty)
        }
    }

    /// What counts as this device's own value follows the place: a preset ends
    /// it at once, and a read that failed does not.
    func testAPresetEndsThisDevicesOwnPlaceAndAFailedReadDoesNot() async throws {
        let harness = try await movableHarness()
        harness.transport.effective = [Self.stored(SubtitlePlace(y: 60))]
        await harness.settings.refreshFromServer()
        XCTAssertTrue(harness.settings.deviceOverriddenKeys.contains(.playerSubtitlePlace))
        harness.transport.effective = []
        await harness.settings.refreshFromServer()
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(y: 60))
        XCTAssertTrue(harness.settings.deviceOverriddenKeys.contains(.playerSubtitlePlace), "no row, so unknown")
        harness.settings.stageSubtitlePreset(.top)
        XCTAssertFalse(harness.settings.deviceOverriddenKeys.contains(.playerSubtitlePlace))
    }

    func testAStyleChangeOrResetKeepsThePlace() async throws {
        let harness = try await movableHarness()
        harness.settings.move(y: 60)
        var small = SubtitleAppearance.default
        small.fontSize = .small
        harness.settings.stageSubtitleAppearance(small)
        await harness.settings.resetSubtitleStyle()
        await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(true)
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(y: 60))
        XCTAssertTrue(harness.transport.batches().isEmpty)
        XCTAssertFalse(harness.transport.deletes().contains(.playerSubtitlePlace))
    }

    /// A move on its way out when a preset is picked lands first, and one
    /// still waiting is dropped, so neither comes back.
    func testAPresetReplacesMovesNotSavedYet() async throws {
        let harness = try await movableHarness()
        await harness.transport.writeGate.block()
        harness.settings.move(y: 60)
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        harness.settings.move(y: 70)
        harness.settings.stageSubtitlePreset(.top)
        // The one being sent fails, and would be sent again by itself.
        harness.transport.failNextWrites(1, with: .transport(description: "offline"))
        await harness.transport.writeGate.release()
        await flush.value
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.writes().map(\.key), [.playerSubtitlePlace])
        XCTAssertEqual(harness.transport.batches().count, 1)
        XCTAssertEqual(harness.settings.subtitlePlacement, SubtitlePlacement(preset: .top))
        XCTAssertFalse(harness.settings.heldDeviceSettingKeys.contains(.playerSubtitlePlace))
    }

    /// A move after a preset that cannot be sent waits for it, or the late
    /// preset would clear the newer place.
    func testANewerMoveFollowsAPresetThatFailedFirst() async throws {
        let harness = try await movableHarness()
        harness.transport.failNextWrites(1, with: .transport(description: "offline"))
        harness.settings.stageSubtitlePreset(.top)
        harness.settings.move(y: 40)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.transport.writes().isEmpty, "the move waits")
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.requests(), ["batch", "batch", "put player.subtitle_place"])
        for batch in harness.transport.batches() { XCTAssertEqual(batch.last, Self.placeClear) }
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(y: 40))
        XCTAssertEqual(harness.settings.subtitleAppearance.position, .top)
    }

    private static let placeClear = SettingValueChange(key: .playerSubtitlePlace, scope: .profileDevice, value: nil)

    /// Both made before anything is sent: the preset takes its clear along,
    /// and the move goes after it.
    func testAPresetAndANewerMoveInOneSaveGoInOrder() async throws {
        let harness = try await movableHarness()
        harness.settings.move(y: 60)
        await harness.settings.flushPendingDeviceSettings()
        harness.transport.reset()
        harness.settings.stageSubtitlePreset(.top)
        harness.settings.move(y: 40)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.requests(), ["batch", "put player.subtitle_place"])
        XCTAssertEqual(harness.transport.batches().first?.last, Self.placeClear)
        XCTAssertEqual(harness.settings.subtitlePlacement, SubtitlePlacement(preset: .top, x: 0, y: 40))
    }

    /// Top is stored while Lower third waits, and Lower third is refused: the
    /// player goes back to Top, which the server holds.
    func testASecondPresetRefusedAfterTheFirstWasStoredGoesBackToTheFirst() async throws {
        let harness = try await movableHarness()
        var top = SubtitleAppearance.default
        top.position = .top
        harness.transport.effective = [.init(
            key: SettingKey.playbackSubtitleAppearance.rawValue, value: try .encoding(top),
            source: .scope(.profile), scope: .profile
        )]
        func isLowerThird(_ value: SettingJSONValue?) -> Bool {
            value?.objectValue?["position"] == .string("lower-third")
        }
        harness.transport.refuseBatch = { $0.contains { isLowerThird($0.value) } ? Self.refusal : nil }
        harness.transport.refuseWrite = { isLowerThird($0.value) ? Self.refusal : nil }
        await harness.transport.writeGate.block()
        harness.settings.stageSubtitlePreset(.top)
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        harness.settings.stageSubtitlePreset(.lowerThird)
        await harness.transport.writeGate.release()
        await flush.value
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("Top is back") { harness.settings.chosenSubtitlePreset == .top }
        XCTAssertEqual(harness.settings.subtitlePlaceFailures, 1)
        XCTAssertEqual(harness.settings.subtitlePlaceFailureMessage.key, LocalizedStringResource.playerSubtitlesMoveSaveFailed.key)
    }

    // MARK: A server that cannot store a preset and clear a place at once

    private static let noBatches = SettingsAPIError.server(status: 501, code: "capability_unsupported", message: nil)

    private func movedHarnessWithoutBatches() async throws -> PlayerSettingsHarness {
        let harness = try await movableHarness()
        harness.settings.move(y: 60)
        await harness.settings.flushPendingDeviceSettings()
        harness.transport.reset()
        harness.transport.refuseBatch = { _ in Self.noBatches }
        return harness
    }

    func testWithoutBatchesAPresetIsStoredBeforeThePlaceIsCleared() async throws {
        let harness = try await movedHarnessWithoutBatches()
        harness.settings.stageSubtitlePreset(.top)
        harness.settings.move(y: 40)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.requests(), [
            "batch", "put playback.subtitle_appearance", "delete playback.subtitle_appearance",
            "delete player.subtitle_place", "put player.subtitle_place",
        ])
        XCTAssertEqual(harness.settings.subtitlePlacement, SubtitlePlacement(preset: .top, x: 0, y: 40))
        XCTAssertEqual(harness.settings.subtitlePlaceFailures, 0)
    }

    /// A clear that did not arrive is sent again, the stored preset is not.
    func testWithoutBatchesALostClearIsSentAgainAlone() async throws {
        let harness = try await movedHarnessWithoutBatches()
        var losses = 1
        harness.transport.refuseDelete = { delete in
            guard delete.key == .playerSubtitlePlace, losses > 0 else { return nil }
            losses -= 1
            return .transport(description: "offline")
        }
        harness.settings.stageSubtitlePreset(.top)
        await harness.settings.flushPendingDeviceSettings()
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.writes().map(\.key), [.playbackSubtitleAppearance])
        XCTAssertEqual(harness.transport.deletes().filter { $0 == .playerSubtitlePlace }.count, 2)
        XCTAssertEqual(harness.settings.subtitlePlacement, SubtitlePlacement(preset: .top))
    }

    /// The preset is stored and the clear refused: the text is still moved,
    /// and the viewer is told that rather than that nothing was saved.
    func testWithoutBatchesARefusedClearKeepsThePresetAndSaysSo() async throws {
        let harness = try await movedHarnessWithoutBatches()
        var top = SubtitleAppearance.default
        top.position = .top
        harness.transport.effective = [Self.stored(SubtitlePlace(y: 60)), .init(
            key: SettingKey.playbackSubtitleAppearance.rawValue, value: try .encoding(top),
            source: .scope(.profile), scope: .profile
        )]
        harness.transport.refuseDelete = { $0.key == .playerSubtitlePlace ? Self.refusal : nil }
        harness.settings.stageSubtitlePreset(.top)
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the refusal is handled") { harness.settings.subtitlePlaceFailures == 1 }
        try await waitUntil("the server is asked again") { !harness.transport.effectiveCalls().isEmpty }
        XCTAssertEqual(harness.settings.subtitlePlacement, SubtitlePlacement(preset: .top, x: 0, y: 60))
        XCTAssertEqual(harness.settings.subtitlePlaceFailureMessage.key, LocalizedStringResource.playerSubtitlesMoveClearFailed.key)
    }

    /// A style change made while a preset is being saved takes over its clear
    /// in case it fails. It must not clear a move made after it.
    func testAStyleChangeDuringAPresetDoesNotClearANewerMove() async throws {
        let harness = try await movableHarness()
        await harness.transport.writeGate.block()
        harness.settings.stageSubtitlePreset(.top)
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        var small = harness.settings.subtitleAppearance
        small.fontSize = .small
        harness.settings.stageSubtitleAppearance(small)
        harness.settings.move(y: 40)
        await harness.transport.writeGate.release()
        await flush.value
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.requests().last, "put player.subtitle_place")
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(y: 40))
    }

    func testARefusedPresetKeepsBothOldValues() async throws {
        let harness = try await movableHarness()
        var stored = SubtitleAppearance.default
        stored.position = .lowerThird
        harness.transport.effective = [Self.stored(SubtitlePlace(x: 3, y: 30)), .init(
            key: SettingKey.playbackSubtitleAppearance.rawValue, value: try .encoding(stored),
            source: .scope(.profile), scope: .profile
        )]
        await harness.settings.refreshFromServer()
        harness.transport.failNextWrites(1, with: Self.refusal)
        harness.settings.stageSubtitlePreset(.top)
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("both are back") { harness.settings.subtitleAppearance.position == .lowerThird }
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(x: 3, y: 30))
        XCTAssertEqual(harness.settings.subtitlePlaceFailures, 1)
    }

    private static let offline = SettingsAPIError.transport(description: "offline")

    private static func storedPreset(_ preset: SubtitlePositionPreset) throws -> EffectiveSettingValue {
        var style = SubtitleAppearance.default
        style.position = preset
        return .init(key: SettingKey.playbackSubtitleAppearance.rawValue, value: try .encoding(style),
                     source: .scope(.profile), scope: .profile)
    }

    private static func isTop(_ value: SettingJSONValue?) -> Bool {
        value?.objectValue?["position"] == .string("top")
    }

    /// Lower third for the profile and text moved to 60, on a server that refuses Top.
    private func harnessRefusingTop(ownStyle: Bool = false, batches: Bool = true) async throws -> PlayerSettingsHarness {
        let harness = try await movableHarness()
        harness.transport.effective = [Self.stored(SubtitlePlace(y: 60)), try Self.storedPreset(.lowerThird)]
        await harness.settings.refreshFromServer()
        if ownStyle { await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(true) }
        harness.transport.reset()
        harness.transport.refuseBatch = {
            guard batches else { return Self.noBatches }
            return $0.contains { Self.isTop($0.value) } ? Self.refusal : nil
        }
        harness.transport.refuseWrite = { Self.isTop($0.value) ? Self.refusal : nil }
        return harness
    }

    /// The preset goes back without asking the server, so a later style
    /// change does not send the refused one again.
    func testARefusedPresetIsNotSentAgainWhenTheServerCannotBeRead() async throws {
        for (ownStyle, batches) in [(false, true), (true, true), (false, false), (true, false)] {
            let name = "own style \(ownStyle), batches \(batches)"
            let harness = try await harnessRefusingTop(ownStyle: ownStyle, batches: batches)
            harness.transport.effectiveError = Self.offline
            harness.settings.stageSubtitlePreset(.top)
            await harness.settings.flushPendingDeviceSettings()
            try await waitUntil("the refusal is handled") { harness.settings.subtitlePlaceFailures == 1 }
            XCTAssertEqual(harness.settings.subtitleAppearance.position, .lowerThird, name)
            XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(y: 60), name)

            harness.transport.reset()
            var small = harness.settings.subtitleAppearance
            small.fontSize = .small
            await harness.settings.setSubtitleAppearance(small)
            XCTAssertEqual(harness.transport.writes().map(\.scope), [ownStyle ? .profileDevice : .profile], name)
            XCTAssertEqual(try members(of: harness.transport.writes().first?.value)["position"], .string("lower-third"), name)
        }
    }

    /// The style change comes before the settings heard of the refusal, and
    /// started from the preset still shown.
    func testAStyleChangeRightAfterARefusedPresetDoesNotCarryIt() async throws {
        let transport = FakeSettingsTransport()
        let harness = try PlayerSettingsHarness()
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .milliseconds(10))
        let settings = PlayerSettings(defaults: harness.defaults, flusher: flusher)
        transport.revision = SettingKey.subtitlePlaceRevision
        transport.effective = [try Self.storedPreset(.lowerThird)]
        await settings.refreshFromServer()
        transport.refuseBatch = { _ in Self.refusal }
        await MainActor.run {
            settings.stageSubtitlePreset(.top)
            // Holds the main actor while the queue sends the preset by itself.
            let deadline = Date.now.addingTimeInterval(5)
            while flusher.hasPendingWrites, .now < deadline { usleep(1000) }
            XCTAssertEqual(settings.subtitleAppearance.position, .top, "the refusal is not handled yet")
            var small = settings.subtitleAppearance
            small.fontSize = .small
            settings.stageSubtitleAppearance(small)
            XCTAssertEqual(settings.subtitleAppearance.position, .lowerThird)
            XCTAssertEqual(settings.subtitleAppearance.fontSize, .small)
        }
        await settings.flushPendingDeviceSettings()
        XCTAssertEqual(try members(of: transport.writes().last?.value)["position"], .string("lower-third"))
    }

    /// The preset is refused and a move made after it is stored: the preset
    /// jumps back, which the viewer is told once.
    func testARefusedPresetIsReportedOnceAlsoWhenANewerMoveWasStored() async throws {
        let harness = try await harnessRefusingTop()
        harness.settings.stageSubtitlePreset(.top)
        harness.settings.move(y: 40)
        harness.transport.effective[0] = Self.stored(SubtitlePlace(y: 40))
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the preset is back") { harness.settings.subtitleAppearance.position == .lowerThird }
        XCTAssertEqual(harness.transport.requests(), ["batch", "put player.subtitle_place"])
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(y: 40))
        XCTAssertEqual(harness.settings.subtitlePlaceFailures, 1)
        XCTAssertEqual(harness.settings.subtitlePlaceFailureMessage.key, LocalizedStringResource.playerSubtitlesMoveSaveFailed.key)
    }

    /// Top is being saved when Bottom is picked and "This device only" is
    /// turned off. Top is refused, and the clear that came with Bottom stays.
    func testAPresetPickedAfterARefusedOneStillClearsThePlaceWhenTheSwitchGoesOff() async throws {
        let harness = try await harnessRefusingTop(ownStyle: true)
        await harness.transport.writeGate.block()
        harness.settings.stageSubtitlePreset(.top)
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        harness.settings.stageSubtitlePreset(.bottom)
        harness.transport.effective[0] = Self.stored(SubtitlePlace())
        let off = Task { await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(false) }
        try await waitUntil("the switch is off") { !harness.settings.subtitleUsesDeviceAppearanceOverride }
        await harness.transport.writeGate.release()
        await flush.value
        await off.value
        XCTAssertEqual(harness.transport.batches().count, 2)
        XCTAssertEqual(harness.transport.batches().last?.last, Self.placeClear)
        XCTAssertEqual(harness.settings.subtitlePlacement, SubtitlePlacement(preset: .lowerThird))
    }

    /// A preset and then "This device only" off end the same whether each was
    /// stored at once or both went together later: the profile's preset, and
    /// text that is not moved.
    func testAPresetThenTheSwitchOffEndsTheSameOfflineAndOnline() async throws {
        for online in [true, false] {
            let harness = try await harnessRefusingTop(ownStyle: true)
            harness.transport.refuseWrite = online ? nil : { _ in Self.offline }
            harness.transport.refuseBatch = online ? nil : { _ in Self.offline }
            harness.transport.refuseDelete = online ? nil : { _ in Self.offline }
            harness.transport.effectiveError = online ? nil : Self.offline
            harness.settings.stageSubtitlePreset(.top)
            await harness.settings.flushPendingDeviceSettings()
            harness.transport.effective = [Self.stored(SubtitlePlace()), try Self.storedPreset(.lowerThird)]
            await harness.settings.setUnifiedSubtitleDeviceOverrideEnabled(false)
            if !online {
                XCTAssertEqual(harness.settings.subtitlePlacement, SubtitlePlacement(preset: .lowerThird), "shown while offline")
                harness.transport.reset()
                harness.transport.refuseWrite = nil
                harness.transport.refuseBatch = nil
                harness.transport.refuseDelete = nil
                harness.transport.effectiveError = nil
                await harness.settings.retryHeldDeviceSettingChanges()
                await harness.settings.refreshFromServer()
            }
            XCTAssertEqual(harness.settings.subtitlePlacement, SubtitlePlacement(preset: .lowerThird), "online \(online)")
            XCTAssertFalse(harness.settings.subtitleUsesDeviceAppearanceOverride)
            XCTAssertEqual(harness.transport.batches().count, 1, "online \(online)")
            let batch = try XCTUnwrap(harness.transport.batches().first)
            XCTAssertEqual(batch.map(\.scope), [.profileDevice, .profileDevice], "the profile's style is left alone")
            XCTAssertEqual(batch.last, Self.placeClear)
            XCTAssertEqual(Self.isTop(batch.first?.value), online)
            XCTAssertEqual(harness.transport.deletes().contains(.playbackSubtitleAppearance), online)
            XCTAssertEqual(harness.settings.subtitlePlaceFailures, 0)
        }
    }

    /// The profile has the preset and only this device's own style could not
    /// be cleared: the message does not say that nothing was saved.
    func testWithoutBatchesARefusedOverrideClearKeepsTheStoredPreset() async throws {
        let harness = try await movedHarnessWithoutBatches()
        harness.transport.refuseDelete = { _ in Self.refusal }
        harness.transport.effectiveError = Self.offline
        harness.settings.stageSubtitlePreset(.top)
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the refusal is handled") { harness.settings.subtitlePlaceFailures == 1 }
        XCTAssertEqual(harness.settings.subtitlePlaceFailureMessage.key, LocalizedStringResource.playerSubtitlesMoveClearFailed.key)
        XCTAssertEqual(harness.settings.subtitlePlacement, SubtitlePlacement(preset: .top, x: 0, y: 60))
    }

    /// The cleared place is not what a refused move made meanwhile goes back
    /// to, also when the server had cleared it already.
    func testAChangeRefusedAfterARepeatedClearGoesBackToThePreset() async throws {
        let harness = try await movableHarness()
        harness.settings.move(y: 60)
        await harness.settings.flushPendingDeviceSettings()
        harness.transport.failNextDeletes(1, with: .noValueAtScope)
        await harness.transport.writeGate.block()
        harness.settings.resetSubtitlePlace()
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        harness.transport.failNextWrites(1, with: Self.refusal)
        harness.settings.move(y: 80)
        await harness.transport.writeGate.release()
        await flush.value
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the refusal is handled") { harness.settings.subtitlePlaceFailures == 1 }
        XCTAssertFalse(harness.settings.subtitlePlace.isMoved)
    }

    func testARefusedResetKeepsThePlace() async throws {
        let harness = try await movableHarness()
        harness.settings.move(y: 60)
        await harness.settings.flushPendingDeviceSettings()
        harness.transport.failNextDeletes(1, with: Self.refusal)
        harness.settings.resetSubtitlePlace()
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the refusal is handled") { harness.settings.subtitlePlaceFailures == 1 }
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(y: 60))
        XCTAssertEqual(harness.settings.subtitlePlaceFailureMessage.key, LocalizedStringResource.playerSubtitlesMoveResetFailed.key)
    }

    /// The answer to a read still has the place a preset on its way removes.
    func testARefreshDoesNotBringBackAPlaceBeingCleared() async throws {
        let harness = try await movableHarness()
        harness.transport.effective = [Self.stored(SubtitlePlace(y: 60))]
        await harness.settings.refreshFromServer()
        harness.transport.failNextWrites(9, with: .transport(description: "offline"))
        harness.settings.stageSubtitlePreset(.top)
        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.settings.subtitlePlace.isMoved)
        XCTAssertEqual(harness.settings.subtitleAppearance.position, .top)
    }

    // MARK: - Offline and older servers

    private func relaunched(
        _ transport: FakeSettingsTransport, _ defaults: UserDefaults, scope: String
    ) -> PlayerSettings {
        PlayerSettings(
            defaults: defaults,
            flusher: PlayerSettingsFlusher(
                transport: transport, debounce: .seconds(600), retryPolicy: .init(maximumAutomaticRetries: 0),
                journal: UserDefaultsSettingsWriteJournal(
                    defaults: defaults, profileProvider: { "p" }, scopeProvider: { scope }
                )
            ),
            scopeIdentifier: { scope }
        )
    }

    /// Moves and presets made offline are sent after a relaunch in the order
    /// they were made.
    func testMovesAndPresetsMadeOfflineReplayAfterARelaunch() async throws {
        typealias Step = @MainActor (PlayerSettings) -> Void
        let move: Step = { $0.updateSubtitlePlace { $0.y = 40 } }
        let preset: Step = { $0.stageSubtitlePreset(.top) }
        for (name, steps, batches, places) in [
            ("a move", [move], 0, 1), ("a preset", [preset], 1, 0),
            ("a move, then a preset", [move, preset], 1, 0), ("a preset, then a move", [preset, move], 1, 1),
        ] as [(String, [Step], Int, Int)] {
            let harness = try PlayerSettingsHarness()
            let scope = "relaunch-\(UUID().uuidString)"
            harness.defaults.set(true, forKey: "player.serverDeviceSettingsMigration.\(scope)")
            let before = relaunched(harness.transport, harness.defaults, scope: scope)
            await before.refreshFromServer()
            harness.transport.failNextWrites(99, with: .transport(description: "offline"))
            for step in steps {
                step(before)
                await before.flushPendingDeviceSettings()
            }

            harness.transport.succeedFromNowOn()
            harness.transport.reset()
            let after = relaunched(harness.transport, harness.defaults, scope: scope)
            XCTAssertEqual(after.subtitlePlacement, before.subtitlePlacement, name)
            await after.refreshFromServer()
            await after.retryHeldDeviceSettingChanges()
            XCTAssertEqual(harness.transport.batches().count, batches, name)
            XCTAssertEqual(harness.transport.writes().map(\.key), Array(repeating: .playerSubtitlePlace, count: places), name)
            XCTAssertEqual(after.subtitlePlacement, before.subtitlePlacement, name)
        }
    }

    /// The server refuses a move sent after a relaunch: the text goes to the
    /// place the server answered with.
    func testAMoveRefusedAfterARelaunchGoesBackToTheServersPlace() async throws {
        let harness = try PlayerSettingsHarness()
        let scope = "relaunch-\(UUID().uuidString)"
        harness.defaults.set(true, forKey: "player.serverDeviceSettingsMigration.\(scope)")
        harness.transport.effective = [Self.stored(SubtitlePlace(y: 30))]
        let before = relaunched(harness.transport, harness.defaults, scope: scope)
        await before.refreshFromServer()
        before.move(y: 60)

        harness.transport.refuseWrite = { _ in Self.refusal }
        let after = relaunched(harness.transport, harness.defaults, scope: scope)
        await after.refreshFromServer()
        try await waitUntil("the refusal is handled") { after.subtitlePlaceFailures == 1 }
        XCTAssertEqual(after.subtitlePlace, SubtitlePlace(y: 30))
    }

    /// Presets work as they always did where a server stores no place, and
    /// nothing about one reaches it.
    func testAnOlderServerGetsPresetsAndNeverHearsOfAPlace() async throws {
        let harness = try PlayerSettingsHarness()
        // Picked before the server is known.
        harness.settings.stageSubtitlePreset(.top)
        XCTAssertEqual(harness.settings.chosenSubtitlePreset, .top)
        harness.settings.move(y: 60)
        XCTAssertFalse(harness.settings.subtitlePlace.isMoved, "not offered yet")

        harness.transport.revision = SettingKey.subtitlePlaceRevision - 1
        await harness.settings.refreshFromServer()
        await harness.settings.flushPendingDeviceSettings()
        harness.settings.stageSubtitlePreset(.lowerThird)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.transport.batches().isEmpty)
        XCTAssertEqual(harness.transport.writes().map(\.key), [.playbackSubtitleAppearance, .playbackSubtitleAppearance])
        XCTAssertEqual(try members(of: harness.transport.writes().last?.value)["position"], .string("lower-third"))
        XCTAssertFalse(harness.transport.deletes().contains(.playerSubtitlePlace))
        XCTAssertFalse(harness.transport.effectiveCalls().joined().contains(.playerSubtitlePlace))
        XCTAssertEqual(harness.settings.chosenSubtitlePreset, .lowerThird)
    }

    /// A move still owed when the server turns out to store no place goes.
    func testAnOlderServerDropsAMoveStillOwed() async throws {
        let harness = try await movableHarness()
        harness.transport.failNextWrites(1, with: .transport(description: "offline"))
        harness.settings.move(y: 60)
        await harness.settings.flushPendingDeviceSettings()
        harness.transport.revision = SettingKey.subtitlePlaceRevision - 1
        harness.transport.failNextWrites(1, with: .transport(description: "offline"))
        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.settings.subtitlePlace.isMoved)
        harness.transport.reset()
        harness.transport.succeedFromNowOn()
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.transport.writes().isEmpty)
    }

    // MARK: - The player

    private func track(_ codec: String) -> PlayerTrack {
        PlayerTrack(
            trackId: 7, kind: .sub, title: nil, lang: "en", codec: codec, audioChannelCount: nil, bitrate: nil,
            isDefault: false, isForced: false, isHearingImpaired: false, isExternal: false, isSelected: true,
            ffIndex: 7, srcId: nil
        )
    }

    /// Pictures only have presets, so one picked for them leaves moved text
    /// where it is. A remote's preset is for whatever comes next too.
    func testAPresetPickedForPicturesKeepsThePlaceOfText() async throws {
        let harness = try await movableHarness()
        let player = PlayerViewModel(settings: harness.settings)
        defer { player.cleanup() }
        harness.settings.move(x: 5, y: 60)
        player.subtitleTracks = [track("hdmv_pgs_subtitle")]
        player.selectedSubtitleId = 7
        XCTAssertEqual(player.chosenSubtitlePreset, .bottom)
        player.pickSubtitlePreset(.top)
        XCTAssertEqual(player.chosenSubtitlePreset, .top)
        XCTAssertEqual(player.subtitlePlacement, SubtitlePlacement(preset: .top))
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(x: 5, y: 60))

        player.subtitleTracks = [track("subrip")]
        XCTAssertNil(player.chosenSubtitlePreset)
        player.pickSubtitlePreset(.top)
        XCTAssertEqual(harness.settings.subtitlePlacement, SubtitlePlacement(preset: .top))

        harness.settings.move(x: 5, y: 60)
        player.subtitleTracks = [track("hdmv_pgs_subtitle")]
        player.setSubtitlePosition(.lowerThird)
        XCTAssertEqual(harness.settings.subtitlePlacement, SubtitlePlacement(preset: .lowerThird))
    }

    func testARefusedMoveGoesBackToTheLastStoredPlace() async throws {
        let harness = try await movableHarness()
        let stored = SubtitlePlace(x: 3, y: 30)
        harness.settings.move(x: 3, y: 30)
        await harness.settings.flushPendingDeviceSettings()

        harness.transport.failNextWrites(1, with: Self.refusal)
        harness.settings.move(x: 3, y: 80)
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the refusal is handled") { harness.settings.subtitlePlaceFailures > 0 }
        XCTAssertEqual(harness.settings.subtitlePlace, stored)
        XCTAssertEqual(harness.settings.subtitlePlaceFailures, 1)
    }

    /// Neither move was ever stored, so the text does not stop at the first.
    func testMovesRefusedOneAfterTheOtherGoBackToTheStoredPlace() async throws {
        let harness = try await movableHarness()
        harness.transport.failNextWrites(2, with: Self.refusal)
        await harness.transport.writeGate.block()
        harness.settings.move(y: 60)
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        harness.settings.move(y: 90)
        await harness.transport.writeGate.release()
        await flush.value
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the refusal is handled") { harness.settings.subtitlePlaceFailures > 0 }
        XCTAssertFalse(harness.settings.subtitlePlace.isMoved)
        harness.transport.reset()
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.transport.writes().isEmpty, "a refused move is not sent again")
    }

    #if os(iOS)
    /// Repeated taps in one spot have to keep hitting the same arrow.
    func testTheArrowsStayPutWhileThePlaceChanges() async throws {
        let harness = try await movableHarness()
        let session = SubtitleMoveSession(settings: harness.settings)
        for width in [370.0, 402, 720, 1000] {
            for textSize in [DynamicTypeSize.large, .xxxLarge, .accessibility5] {
                var places: Set<CGFloat> = []
                for (x, y) in [(0, nil), (3, nil), (0, 0), (0, 50), (1, 50), (-1, 50), (0, 100), (1, 100), (20, 100)] as [(Int, Int?)] {
                    harness.settings.move(x: x, y: y)
                    places.insert(try leftArrow(of: session, width: width, textSize: textSize))
                }
                XCTAssertEqual(places.count, 1, "\(width) \(textSize): \(places.sorted())")
            }
        }
    }

    /// The server can hold an empty place, which shows as not moved. Reset
    /// looks and works the same then, and removes it.
    func testResetIsOfferedForAnEmptyStoredPlace() async throws {
        let harness = try await movableHarness()
        harness.transport.effective = [Self.stored(SubtitlePlace())]
        await harness.settings.refreshFromServer()
        let session = SubtitleMoveSession(settings: harness.settings)
        XCTAssertFalse(session.placement.isMoved)
        /// The bar's end, which holds Reset and Done, as its brightest pixel by column.
        func end(of session: SubtitleMoveSession) throws -> [Int] {
            let bar = try barPixels(of: session, width: 1000, textSize: .large)
            let columns = (0..<1000).map { x in Int((0..<36).map { bar[$0 * 1000 + x] }.max() ?? 0) }
            let last = try XCTUnwrap(columns.lastIndex { $0 > 60 }, "the buttons are drawn")
            return Array(columns[(last - 140)...last])
        }
        let moved = try await movableHarness()
        moved.settings.move(y: 40)
        let largest = zip(try end(of: session), try end(of: SubtitleMoveSession(settings: moved.settings))).map { abs($0 - $1) }.max()
        XCTAssertLessThan(try XCTUnwrap(largest), 10, "Reset looks as it does for moved text")

        harness.settings.resetSubtitlePlace()
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.requests(), ["delete player.subtitle_place"])
    }

    /// The steppers of the player's Appearance page change text that can be
    /// moved, or that comes back later, and not a track with its own places.
    func testTheAppearancePageStepsOnlyTextThatCanMove() async throws {
        let harness = try await movableHarness()
        for (codec, selected, enabled) in [("subrip", 7, true), ("subrip", nil, true), ("dvb_teletext", 7, false)]
            as [(String, Int64?, Bool)] {
            let player = PlayerViewModel(settings: harness.settings)
            defer { player.cleanup() }
            player.subtitleTracks = [track(codec)]
            player.selectedSubtitleId = selected
            let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 2400))
            defer { window.isHidden = true; window.rootViewController = nil }
            let before = try await openAppearancePage(of: player, in: window)
            func steppers() -> [UIStepper] {
                views(UIStepper.self, in: window).filter { !before.contains(ObjectIdentifier($0)) }
            }
            try await waitUntil("the page's steppers") { steppers().count >= 2 }
            let place = steppers().sorted { $0.convert(CGPoint.zero, to: window).y < $1.convert(CGPoint.zero, to: window).y }.suffix(2)
            try await waitUntil("\(codec) \(String(describing: selected))") { place.allSatisfy { $0.isEnabled == enabled } }
            guard enabled else { continue }
            // Text as high as its room has one height, and still moves sideways.
            try await waitUntil("the page's measurement") { player.subtitlePanelMeasurement != nil }
            player.subtitlePanelMeasurement?.record(.init(
                pane: SubtitlePane(player: CGSize(width: 390, height: 219)), stackHeight: 400, top: 0
            ))
            try await waitUntil("no way up or down") { place.map(\.isEnabled) == [false, true] }
        }
    }

    /// An upright player has its film in the middle of the screen, so Bottom is
    /// at about 40 there. The page's small preview is not upright: it shows a
    /// preset in its own place, and a step from there goes the way it was asked.
    func testTheAppearancePagesPreviewDoesNotFollowTheUprightPlayer() async throws {
        let harness = try await movableHarness()
        let player = PlayerViewModel(settings: harness.settings)
        defer { player.cleanup() }
        player.subtitleTracks = [track("subrip")]
        player.selectedSubtitleId = 7
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 2400))
        defer { window.isHidden = true; window.rootViewController = nil }
        _ = try await openAppearancePage(of: player, in: window)
        try await waitUntil("the page's measurement") { player.subtitlePanelMeasurement != nil }
        let measurement = try XCTUnwrap(player.subtitlePanelMeasurement)

        /// Lays the text out as the player behind the page does.
        func play() async throws {
            let upright = CGSize(width: 402, height: 874)
            let renderer = ImageRenderer(content: SubtitleStackLayout(
                pane: SubtitlePane(player: upright), textRect: SubtitlePane.widescreen(in: upright),
                placement: player.subtitlePlacement, measurement: measurement
            ) {
                Text(verbatim: "A line of the film").font(.system(size: 14))
            }.frame(width: upright.width, height: upright.height))
            XCTAssertNotNil(renderer.cgImage)
            try await waitUntil("the layout pass") { measurement.settled == measurement.current }
            // One more turn for the page to draw what it learned.
            try await Task.sleep(for: .milliseconds(300))
        }
        func shown() throws -> CGFloat {
            let cell = try XCTUnwrap(views(UICollectionView.self, in: window).last?.cellForItem(at: IndexPath(item: 0, section: 0)))
            return try textMiddle(in: cell.convert(cell.bounds, to: window), of: window)
        }

        for (preset, place) in [(SubtitlePositionPreset.bottom, 0.70...1), (.lowerThird, 0.45...0.75), (.top, 0...0.30)]
            as [(SubtitlePositionPreset, ClosedRange<CGFloat>)] {
            player.pickSubtitlePreset(preset)
            try await play()
            let untouched = try shown()
            XCTAssertTrue(place.contains(untouched / SubtitleAppearancePreview.defaultHeight), "\(preset) at \(untouched)")
            let height = measurement.height(of: player.subtitlePlacement)
            XCTAssertTrue((35...65).contains(height), "\(preset) is stored at its upright height, \(height)")
            // One step can be less than a point beyond the preset.
            for steps in [10, -10] {
                harness.settings.move(y: height + steps)
                try await play()
                let moved = try shown()
                XCTAssertTrue((1...16).contains((untouched - moved) * CGFloat(steps.signum())), "\(preset), \(steps): \(untouched) to \(moved)")
            }
        }
    }

    private func views<V: UIView>(_: V.Type, in view: UIView) -> [V] {
        (view as? V).map { [$0] } ?? view.subviews.flatMap { views(V.self, in: $0) }
    }

    /// Opens the player's settings on their Appearance page. Returns the
    /// steppers of the page before it.
    private func openAppearancePage(of player: PlayerViewModel, in window: UIWindow) async throws -> Set<ObjectIdentifier> {
        window.rootViewController = UIHostingController(
            rootView: PlayerSettingsSheet(viewModel: player, sleepTimer: player.sleepTimer)
        )
        window.isHidden = false
        try await waitUntil("the sheet's list") { views(UICollectionView.self, in: window).first?.numberOfSections ?? 0 > 2 }
        let list = try XCTUnwrap(views(UICollectionView.self, in: window).first)
        let before = Set(views(UIStepper.self, in: window).map(ObjectIdentifier.init))
        let link = IndexPath(item: 0, section: 2)
        list.delegate?.collectionView?(list, didSelectItemAt: link)
        list.delegate?.collectionView?(list, performPrimaryActionForItemAt: link)
        return before
    }

    /// The middle of the white text in `rect`, in points from its top.
    private func textMiddle(in rect: CGRect, of window: UIWindow) throws -> CGFloat {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: rect, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let width = Int(rect.width), height = Int(rect.height)
        var pixels = [UInt8](repeating: 0, count: width * height)
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(try XCTUnwrap(image.cgImage), in: CGRect(origin: .zero, size: CGSize(width: width, height: height)))
        // Not the cell's rounded corners.
        let rows = (0..<height).filter { row in (40..<(width - 40)).contains { pixels[row * width + $0] > 200 } }
        return CGFloat(try XCTUnwrap(rows.first) + XCTUnwrap(rows.last)) / 2
    }

    /// Where the drawn left arrow starts: the first white in the bar's top
    /// row, which begins with the arrows in every layout.
    private func leftArrow(of session: SubtitleMoveSession, width: CGFloat, textSize: DynamicTypeSize) throws -> CGFloat {
        let pixels = try barPixels(of: session, width: width, textSize: textSize)
        let column = (0..<Int(width)).first { x in (0..<36).contains { pixels[$0 * Int(width) + x] > 200 } }
        return CGFloat(try XCTUnwrap(column, "the bar draws its arrows"))
    }

    /// The gray levels of 36 rows through the bar's first row of buttons.
    private func barPixels(of session: SubtitleMoveSession, width: CGFloat, textSize: DynamicTypeSize) throws -> [UInt8] {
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
        return pixels
    }
    #endif

    /// A second language keeps clear of a main track that cannot move, so
    /// there is nothing to move.
    func testATrackWithItsOwnPlacesCannotBeMovedEvenWithASecondLanguage() async throws {
        let harness = try await movableHarness()
        let player = PlayerViewModel(settings: harness.settings)
        defer { player.cleanup() }
        XCTAssertEqual(player.subtitleMoveAvailability, .hidden, "subtitles are off")
        for (codec, expected) in [
            ("subrip", SubtitleMoveAvailability.available), ("mov_text", .available), ("eia_608", .available),
            ("dvb_teletext", .fixedTrack), ("hdmv_pgs_subtitle", .pictureTrack),
        ] {
            player.subtitleTracks = [track(codec)]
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
        harness.transport.failNextWrites(1, with: Self.refusal)
        await harness.transport.writeGate.block()
        harness.settings.move(y: 60)
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        harness.settings.move(y: 90)
        await harness.transport.writeGate.release()
        await flush.value
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the refusal is reported") { harness.settings.rejectedDeviceSettingChange }
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(y: 90))
        XCTAssertEqual(harness.settings.subtitlePlaceFailures, 0)
    }

    /// The next step is sideways and comes before the settings heard that the
    /// height was refused.
    func testASidewaysStepDoesNotKeepARefusedHeight() async throws {
        let harness = try await movableHarness()
        harness.transport.failNextWrites(1, with: Self.refusal)
        harness.settings.move(y: 60)
        // Holds the main actor while the queue sends the move by itself.
        let deadline = Date.now.addingTimeInterval(5)
        while harness.transport.writes().isEmpty, .now < deadline { usleep(10_000) }
        usleep(200_000)
        XCTAssertEqual(harness.settings.subtitlePlacement.y, 60, "the refusal is not handled yet")

        harness.settings.updateSubtitlePlace { $0.x = 5 }
        XCTAssertNil(harness.settings.subtitlePlacement.y)
        XCTAssertEqual(harness.settings.subtitlePlacement.shift, 5)
    }

    /// A move is refused while a newer one waits, and the viewer then drops
    /// the newer one, which could not be sent, for the server's place.
    func testADiscardedMoveTakesAnEarlierRefusalWithIt() async throws {
        let harness = try PlayerSettingsHarness(retryPolicy: .init(maximumAutomaticRetries: 0))
        harness.transport.revision = SettingKey.subtitlePlaceRevision
        await harness.settings.refreshFromServer()
        var answers = [Self.refusal, .transport(description: "offline")]
        harness.transport.refuseWrite = { _ in answers.isEmpty ? nil : answers.removeFirst() }
        await harness.transport.writeGate.block()
        harness.settings.move(y: 60)
        let flush = Task { await harness.settings.flushPendingDeviceSettings() }
        await harness.transport.writeGate.waitUntilEntered()
        harness.settings.move(y: 90)
        await harness.transport.writeGate.release()
        await flush.value
        await harness.settings.flushPendingDeviceSettings()
        try await waitUntil("the newer move is held") { !harness.settings.heldDeviceSettingKeys.isEmpty }

        harness.transport.effective = [Self.stored(SubtitlePlace(y: 30))]
        let discarded = await harness.settings.discardHeldDeviceSettingChanges()
        XCTAssertTrue(discarded)
        harness.settings.updateSubtitlePlace { $0.x = 1 }
        XCTAssertEqual(harness.settings.subtitlePlace, SubtitlePlace(x: 1, y: 30))
        XCTAssertEqual(harness.settings.subtitlePlaceFailures, 0)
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
