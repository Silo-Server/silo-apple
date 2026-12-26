import XCTest
@testable import Silo

/// What an event of the `tv` channel makes the client do. The rules differ
/// per event kind and per revision, and getting one wrong either reloads on
/// every frame or leaves a stale guide after an administrator's edit.
@MainActor
final class LiveTVEventsTests: XCTestCase {
    private func decide(
        _ kind: LiveTVEvent.Kind, _ revision: String?, held: String? = "rev-1"
    ) -> LiveTVEventDecision {
        LiveTVEventDecision.decide(LiveTVEvent(kind: kind, lineupRevision: revision), heldRevision: held)
    }

    // MARK: Decisions

    func testAReconnectSnapshotDropsTheGuideAndReTunesWhateverTheRevision() {
        let same = decide(.snapshot, "rev-1")
        XCTAssertFalse(same.reloadLineup)
        XCTAssertTrue(same.reloadGuide)
        XCTAssertTrue(same.verifyTune)

        let moved = decide(.snapshot, "rev-2")
        XCTAssertTrue(moved.reloadLineup)
        XCTAssertTrue(moved.reloadGuide)
        XCTAssertTrue(moved.verifyTune)
    }

    func testAGuideChangeWithTheSameRevisionReloadsTheGuideOnly() {
        let decision = decide(.guideChanged, "rev-1")

        XCTAssertFalse(decision.reloadLineup)
        XCTAssertTrue(decision.reloadGuide)
        // The tuner hears of it, and asks only when nothing is playing.
        XCTAssertTrue(decision.scheduleMayHaveChanged)
        XCTAssertFalse(decision.lineupChanged)
        XCTAssertFalse(decision.verifyTune)
    }

    func testAGuideChangeWithAnotherOrNoRevisionReloadsTheListsToo() {
        for revision in ["rev-2", nil] {
            let decision = decide(.guideChanged, revision)
            XCTAssertTrue(decision.reloadLineup, "revision \(revision ?? "nil")")
            XCTAssertTrue(decision.reloadGuide)
            XCTAssertTrue(decision.lineupChanged)
        }
    }

    func testACollectionsChangeMattersOnlyWhenTheRevisionMoved() {
        XCTAssertEqual(decide(.collectionsChanged, "rev-1"), LiveTVEventDecision())

        let moved = decide(.collectionsChanged, "rev-2")
        XCTAssertTrue(moved.reloadLineup)
        XCTAssertTrue(moved.reloadGuide)
        XCTAssertTrue(moved.lineupChanged)
    }

    func testOnlyACollectionsChangeCanBeTheEchoOfThisProfilesOwnWrite() {
        // The write already reloaded, so the held revision is the event's:
        // the collections event of the write changes nothing.
        XCTAssertEqual(decide(.collectionsChanged, "rev-1"), LiveTVEventDecision())
        // A guide change with that same revision is not an echo. The server
        // folds a schedule rebuild into it, so it always reads again.
        XCTAssertTrue(decide(.guideChanged, "rev-1").reloadGuide)
    }

    // MARK: Frames

    func testFramesOfTheTVChannelDecodeToEventsAndOthersToNothing() throws {
        func event(_ json: String) throws -> LiveTVEvent? {
            try JSONDecoder().decode(LiveTVRealtime.Frame.self, from: Data(json.utf8)).event(channel: "tv")
        }

        XCTAssertEqual(
            try event(#"{"type":"snapshot","channel":"tv","data":{"lineup_revision":"abc"}}"#),
            LiveTVEvent(kind: .snapshot, lineupRevision: "abc")
        )
        XCTAssertEqual(
            try event(#"{"type":"snapshot","channel":"tv","data":null}"#),
            LiveTVEvent(kind: .snapshot, lineupRevision: nil)
        )
        XCTAssertEqual(
            try event(#"{"type":"event","channel":"tv","event":"tv.guide_changed","data":{"lineup_revision":null}}"#),
            LiveTVEvent(kind: .guideChanged, lineupRevision: nil)
        )
        XCTAssertEqual(
            try event(#"{"type":"event","channel":"tv","event":"tv.collections_changed","data":{"lineup_revision":"z"}}"#),
            LiveTVEvent(kind: .collectionsChanged, lineupRevision: "z")
        )
        XCTAssertNil(try event(#"{"type":"event","channel":"user_state","event":"user_state.changed"}"#))
        XCTAssertNil(try event(#"{"type":"subscribed","channels":["tv"]}"#))
    }

    // MARK: One reload per burst

    func testABurstOfRequestsIsAnsweredByOneReload() {
        let scheduler = LiveTVManualScheduler()
        var runs = 0
        let reloader = LiveTVReloader(settle: 0.3, scheduler: scheduler) { done in
            runs += 1
            done()
        }

        for _ in 0..<6 { reloader.request() }
        scheduler.advance(by: 1)

        XCTAssertEqual(runs, 1)
    }

    func testAReloadInFlightIsNotCutShortAndIsFollowedByExactlyOneMore() {
        let scheduler = LiveTVManualScheduler()
        var runs = 0
        var finish: (@MainActor () -> Void)?
        let reloader = LiveTVReloader(settle: 0.3, scheduler: scheduler) { done in
            runs += 1
            finish = done
        }

        reloader.requestNow()
        XCTAssertEqual(runs, 1)
        // Events and the viewer keep asking while the read is on its way.
        for _ in 0..<4 {
            reloader.request()
            reloader.requestNow()
            scheduler.advance(by: 1)
        }
        XCTAssertEqual(runs, 1)

        finish?()
        XCTAssertEqual(runs, 2)
        finish?()
        scheduler.advance(by: 5)
        XCTAssertEqual(runs, 2)
    }
}
