import CoreGraphics
import XCTest
@testable import Silo

/// Past the buffer, and without previews from the server, a scrub shows a
/// keyframe the engine read ahead of time from around there.
@MainActor
final class ScrubPreviewStandInTests: XCTestCase {
    private var shown: [(width: Int, sourceTime: Double)] = []

    private func makeProvider(_ engine: FakeScrubPreviewEngine) throws -> AetherScrubPreviewProvider {
        let provider = AetherScrubPreviewProvider(engine: engine)
        provider.onPreview = { [weak self] in if let preview = $0 { self?.shown.append((preview.image.width, preview.sourceTime)) } }
        provider.activate(try FakeScrubPreviewEngine.film())
        return provider
    }

    func testAScrubPastTheBufferShowsTheEnginesKeyframe() async throws {
        let engine = FakeScrubPreviewEngine()
        engine.keyframe = { _ in FakeScrubPreviewEngine.image(width: 7) }
        let provider = try makeProvider(engine)

        provider.request(atSourceTime: 2_400)

        let answered = await eventually { !self.shown.isEmpty }
        XCTAssertTrue(answered)
        XCTAssertEqual(shown.map(\.width), [7])
        XCTAssertEqual(shown.map(\.sourceTime), [2_400])
        XCTAssertEqual(engine.keyframesAsked, [2_400])
    }

    func testABufferedStillNeedsNoKeyframe() async throws {
        let engine = FakeScrubPreviewEngine()
        engine.cached = FakeScrubPreviewEngine.image(width: 9)
        let provider = try makeProvider(engine)

        provider.request(atSourceTime: 60)

        let answered = await eventually { !self.shown.isEmpty }
        XCTAssertTrue(answered)
        XCTAssertEqual(shown.map(\.width), [9])
        XCTAssertEqual(engine.keyframesAsked, [])
    }

    /// The width names the target the keyframe was asked for, in minutes.
    func testALateKeyframeShowsForNoOtherTargetOrTitle() async throws {
        let engine = FakeScrubPreviewEngine()
        var held: CheckedContinuation<Void, Never>?
        engine.keyframe = { seconds in
            if seconds == 600 { await withCheckedContinuation { held = $0 } }
            return FakeScrubPreviewEngine.image(width: Int(seconds / 60))
        }
        let provider = try makeProvider(engine)

        provider.request(atSourceTime: 600)
        var isWaiting = await eventually { held != nil }
        XCTAssertTrue(isWaiting)
        let isCancelled = try XCTUnwrap(engine.latestIsCancelled)
        XCTAssertFalse(isCancelled())
        provider.request(atSourceTime: 1_200)
        XCTAssertTrue(isCancelled(), "a drag does not wait for a lookup it has left behind")
        held?.resume()
        let answered = await eventually { !self.shown.isEmpty }
        XCTAssertTrue(answered)
        XCTAssertEqual(shown.map(\.width), [20], "a newer target")

        held = nil
        provider.request(atSourceTime: 600)
        isWaiting = await eventually { held != nil }
        XCTAssertTrue(isWaiting)
        provider.activate(try FakeScrubPreviewEngine.film("another"))
        held?.resume()
        provider.request(atSourceTime: 1_800)
        let answeredAgain = await eventually { self.shown.count > 1 }
        XCTAssertTrue(answeredAgain)
        XCTAssertEqual(shown.map(\.width), [20, 30], "another title")
    }
}
