import XCTest
@testable import Silo

/// The detail page keeps the season pills where the viewer tapped them while
/// the hero above them changes height for the new season.
@MainActor
final class DetailScrollAnchorTests: XCTestCase {
    private final class Clock {
        var now = ContinuousClock.now
    }

    private func anchor(_ clock: Clock) -> DetailScrollAnchor {
        DetailScrollAnchor(now: { clock.now })
    }

    private func geometry(offset: CGFloat, max: CGFloat = 2000) -> DetailScrollAnchor.Geometry {
        DetailScrollAnchor.Geometry(offset: offset, minOffset: 0, maxOffset: max)
    }

    /// The pills sit 300pt down the page's content, the page scrolled 250pt,
    /// so they show 50pt from the top. The hero loses 120pt (Play and the
    /// version card): the page scrolls up by as much, and the pills stay
    /// 50pt from the top instead of sliding under the title bar.
    func testTheHeldViewStaysWhereItWasWhenContentAboveItShrinks() {
        let clock = Clock()
        let anchor = anchor(clock)
        anchor.scrolled(geometry(offset: 250))
        anchor.anchorMoved(to: 300)
        anchor.hold()

        anchor.anchorMoved(to: 180)
        XCTAssertEqual(anchor.target?.offset, 130)

        // The scroll lands; nothing more to do, and later reports of the
        // same layout ask for nothing new.
        anchor.scrolled(geometry(offset: 130))
        anchor.anchorMoved(to: 180)
        XCTAssertNil(anchor.target)
    }

    /// Content above that grows moves the page down by as much.
    func testTheHeldViewStaysWhereItWasWhenContentAboveItGrows() {
        let anchor = anchor(Clock())
        anchor.scrolled(geometry(offset: 250))
        anchor.anchorMoved(to: 300)
        anchor.hold()
        anchor.anchorMoved(to: 360)
        XCTAssertEqual(anchor.target?.offset, 310)
    }

    /// The page cannot scroll above its top or past its end: near the top
    /// it stops at 0 (the pills then move up, still on screen).
    func testTheCorrectionStaysInsideTheScrollableRange() {
        let anchor = anchor(Clock())
        anchor.scrolled(geometry(offset: 60))
        anchor.anchorMoved(to: 300)
        anchor.hold()
        anchor.anchorMoved(to: 180)
        XCTAssertEqual(anchor.target?.offset, 0)

        let nearEnd = self.anchor(Clock())
        nearEnd.scrolled(geometry(offset: 250, max: 270))
        nearEnd.anchorMoved(to: 300)
        nearEnd.hold()
        nearEnd.anchorMoved(to: 360)
        XCTAssertEqual(nearEnd.target?.offset, 270)
    }

    /// Without a hold (the page loading, the viewer scrolling) layout
    /// changes move nothing, and a hold ends when the viewer scrolls or
    /// once the selection has had time to settle.
    func testOnlyAHeldSelectionMovesThePage() {
        let clock = Clock()
        let anchor = anchor(clock)
        anchor.scrolled(geometry(offset: 250))
        anchor.anchorMoved(to: 300)
        anchor.anchorMoved(to: 180)
        XCTAssertNil(anchor.target)

        anchor.hold()
        anchor.release()
        anchor.anchorMoved(to: 100)
        XCTAssertNil(anchor.target)

        anchor.hold()
        clock.now += DetailScrollAnchor.holdDuration + .milliseconds(1)
        anchor.anchorMoved(to: 40)
        XCTAssertNil(anchor.target)
    }

    /// A later hold that needs the offset an earlier hold already asked for
    /// still moves the page: the pills go 0 → 120 on one tap, the viewer
    /// scrolls on, and the next tap needs 120 again.
    func testALaterHoldCanAskForTheOffsetAnEarlierHoldAskedFor() {
        let anchor = anchor(Clock())
        anchor.scrolled(geometry(offset: 0))
        anchor.anchorMoved(to: 300)
        anchor.hold()
        anchor.anchorMoved(to: 420)
        XCTAssertEqual(anchor.target?.offset, 120)
        anchor.scrolled(geometry(offset: 120))

        anchor.release()
        anchor.scrolled(geometry(offset: 240))
        anchor.hold()
        anchor.anchorMoved(to: 300)
        XCTAssertEqual(anchor.target?.offset, 120)
        XCTAssertEqual(anchor.target?.id, 2)
    }

    /// A scroll the page did not ask for (a status-bar tap scrolling to the
    /// top, the keyboard, VoiceOver) ends the hold, so it is not undone.
    /// The anchor's own scroll, still on its way, does not.
    func testAScrollDuringAHoldIsNotUndone() {
        let anchor = anchor(Clock())
        anchor.scrolled(geometry(offset: 250))
        anchor.anchorMoved(to: 300)
        anchor.hold()
        anchor.anchorMoved(to: 180)
        XCTAssertEqual(anchor.target?.offset, 130)

        // Its own correction animating there keeps the hold.
        anchor.scrollPhaseChanged(to: .animating)
        anchor.scrolled(geometry(offset: 130))
        anchor.anchorMoved(to: 240)
        XCTAssertEqual(anchor.target?.offset, 190)
        anchor.scrolled(geometry(offset: 190))

        // A status-bar tap scrolls to the top: the page stays there.
        anchor.scrollPhaseChanged(to: .animating)
        anchor.scrolled(geometry(offset: 0))
        anchor.anchorMoved(to: 180)
        XCTAssertNil(anchor.target)

        // The page's end shrinks below the offset the anchor asked for, so
        // its correction stops at the new end; a status-bar tap after that
        // still ends the hold.
        let clamped = self.anchor(Clock())
        clamped.scrolled(geometry(offset: 250))
        clamped.anchorMoved(to: 300)
        clamped.hold()
        clamped.anchorMoved(to: 420)
        XCTAssertEqual(clamped.target?.offset, 370)
        clamped.scrolled(geometry(offset: 340, max: 340))
        clamped.scrollPhaseChanged(to: .animating)
        clamped.scrolled(geometry(offset: 0, max: 340))
        clamped.anchorMoved(to: 400)
        XCTAssertNil(clamped.target)
    }

    /// A scroll that takes over while the anchor's own correction is still
    /// on its way leaves the page where that scroll put it once it stops.
    func testAScrollThatTakesOverTheCorrectionEndsTheHold() {
        let anchor = anchor(Clock())
        anchor.scrolled(geometry(offset: 250))
        anchor.anchorMoved(to: 300)
        anchor.hold()
        anchor.anchorMoved(to: 180)
        XCTAssertEqual(anchor.target?.offset, 130)

        anchor.scrollPhaseChanged(to: .animating)
        anchor.scrolled(geometry(offset: 200))
        // A status-bar tap takes the page to the top instead.
        anchor.scrolled(geometry(offset: 0))
        anchor.scrollPhaseChanged(to: .idle)
        anchor.anchorMoved(to: 150)
        XCTAssertNil(anchor.target)
    }

    /// The page reports it is already where the hold wants it (here held
    /// at its end) before the scroll view has acted on a correction queued
    /// earlier: that correction is dropped, so it cannot move the pills off
    /// the spot the page settled on.
    func testLandingDropsACorrectionQueuedEarlier() {
        let anchor = anchor(Clock())
        anchor.scrolled(geometry(offset: 250))
        anchor.anchorMoved(to: 300)
        anchor.hold()
        anchor.anchorMoved(to: 420)
        XCTAssertEqual(anchor.target?.offset, 370)

        anchor.scrolled(geometry(offset: 340, max: 340))
        XCTAssertNil(anchor.target)
    }

    /// A tap that leaves the hero as it was, then a scroll the viewer
    /// starts (a status-bar tap) whose new offset arrives before its scroll
    /// phase: the anchor does not ask to go back, and the scroll ends the
    /// hold.
    func testAScrollReportedBeforeItsPhaseIsNotUndone() {
        let anchor = anchor(Clock())
        anchor.scrolled(geometry(offset: 250))
        anchor.anchorMoved(to: 300)
        anchor.hold()

        anchor.scrolled(geometry(offset: 0))
        XCTAssertNil(anchor.target)
        anchor.scrollPhaseChanged(to: .animating)
        anchor.anchorMoved(to: 180)
        XCTAssertNil(anchor.target)
    }

    /// The same, on a 3x screen where positions fall on thirds of a point:
    /// working the hold's goal back out of those positions can land a hair
    /// off the offset the hold began at, which still counts as where the
    /// page already was.
    func testAScrollReportedBeforeItsPhaseIsNotUndoneOnFractionalPositions() {
        let top: CGFloat = 300 + 1.0 / 3
        let offset: CGFloat = 14 + 1.0 / 3
        XCTAssertNotEqual(top - (top - offset), offset, "these positions must drift to exercise the case")

        let anchor = anchor(Clock())
        anchor.scrolled(geometry(offset: offset))
        anchor.anchorMoved(to: top)
        anchor.hold()

        anchor.scrolled(geometry(offset: 0))
        XCTAssertNil(anchor.target)
    }

    /// Ending a hold drops a correction the scroll view has not acted on yet.
    func testReleasingDropsAnUnsentCorrection() {
        let anchor = anchor(Clock())
        anchor.scrolled(geometry(offset: 250))
        anchor.anchorMoved(to: 300)
        anchor.hold()
        anchor.anchorMoved(to: 180)
        XCTAssertNotNil(anchor.target)

        anchor.scrollPhaseChanged(to: .interacting)
        XCTAssertNil(anchor.target)
    }
}
