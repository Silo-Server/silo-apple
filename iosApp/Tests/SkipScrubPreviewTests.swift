import XCTest
@testable import Silo

/// The first skip seeks at once; a burst's later skips set `isScrubbing` while
/// their one seek waits. The scrub preview (bubble, faded controls, taller bar)
/// belongs to scrubs the viewer drives, never to a skip.
@MainActor
final class SkipScrubPreviewTests: XCTestCase {
    func testTheFirstSkipSeeksAtOnce() {
        let player = makePlayer(at: 100)
        player.skipForward(10)
        XCTAssertFalse(player.isScrubbing)
        XCTAssertEqual(player.currentTime, 110)
        XCTAssertFalse(player.showsScrubPreview)
    }

    /// The Apple TV controls that a skip opens give the timeline focus, so the
    /// next Left or Right skips again instead of moving along the buttons.
    func testASkipKeepsTheViewerOnTheTimeline() {
        let player = makePlayer(at: 100)
        XCTAssertFalse(player.isWorkingTimeline)
        player.skipForward(10)
        XCTAssertFalse(player.isScrubbing)
        XCTAssertTrue(player.isWorkingTimeline)
    }

    func testABurstAddsUpAndWaitsWithoutThePreview() {
        let player = makePlayer(at: 100)
        player.skipForward(10)
        player.skipForward(10)
        player.skipForward(10)
        XCTAssertTrue(player.isScrubbing)
        XCTAssertEqual(player.scrubPreviewTime, 130)
        XCTAssertFalse(player.showsScrubPreview)
    }

    func testOnlyASkipOnItsOwnSeeksAtOnce() {
        func atOnce(_ since: Duration?, scrubbing: Bool = false, party: Bool = false) -> Bool {
            SkipBurst.seeksAtOnce(sinceLastSkip: since, isScrubbing: scrubbing, playsTogether: party)
        }
        XCTAssertTrue(atOnce(nil))
        XCTAssertTrue(atOnce(SkipBurst.window))
        XCTAssertFalse(atOnce(.milliseconds(120)))
        XCTAssertFalse(atOnce(nil, scrubbing: true))
        XCTAssertFalse(atOnce(nil, party: true))
    }

    func testADragShowsThePreview() {
        let player = makePlayer(at: 100)
        player.beginScrub(fraction: 0.5)
        XCTAssertTrue(player.showsScrubPreview)
    }

    /// A finger that lands while a skip is pending takes over the scrub: the
    /// preview shows, and the skip's delayed seek must not land under it.
    func testADragDuringAPendingSkipShowsThePreviewAndHoldsTheSeek() async throws {
        let player = makePlayer(at: 100)
        player.skipForward(10)
        player.skipForward(10)
        player.beginScrub(fraction: 0.5)
        XCTAssertTrue(player.showsScrubPreview)
        // Past the skip's debounce.
        try await Task.sleep(for: PlayerViewModel.skipDebounce + .milliseconds(200))
        XCTAssertTrue(player.isScrubbing)
        XCTAssertEqual(player.scrubPreviewTime, player.duration * 0.5)
    }

    #if os(iOS) || os(macOS)
    func testATrackpadSwipeAfterASkipShowsThePreview() {
        let player = makePlayer(at: 100)
        player.skipForward(10)
        player.skipForward(10)
        player.trackpadScrubBegan()
        player.trackpadScrubMoved(by: CGSize(width: 40, height: 0))
        XCTAssertTrue(player.isTrackpadScrubbing)
        XCTAssertTrue(player.showsScrubPreview)
    }
    #endif

    private func makePlayer(at time: Double) -> PlayerViewModel {
        let player = PlayerViewModel()
        player.duration = 3_600
        player.currentTime = time
        return player
    }
}
