#if os(tvOS)
import XCTest
@testable import Silo

/// What the rows under the Apple TV player's buttons and the channel list's
/// side menu hold.
@MainActor
final class TVPlayerRowsTests: XCTestCase {
    private func defaults() throws -> SharedDefaults {
        let name = "TVPlayerRowsTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { suite.removePersistentDomain(forName: name) }
        return SharedDefaults(suite: suite, standard: suite)
    }

    private func channel(_ id: Int) -> LiveTVOnNowItem { LiveTVOnNowItem(channel: LiveTVChannel(id: "\(id)", name: "Channel \(id)")) }

    func testRecentChannelsAreKeptNewestFirstForEachProfile() throws {
        let defaults = try defaults()
        let first = LiveTVRecentStore(defaults: defaults, owner: { "server|a" })
        for id in 1...25 { first.note("\(id)") }
        first.note("20")

        XCTAssertEqual(first.load().prefix(3), ["20", "25", "24"])
        XCTAssertEqual(first.load().count, LiveTVRecentStore.limit)
        XCTAssertEqual(LiveTVRecentStore(defaults: defaults, owner: { "server|b" }).load(), [])
        XCTAssertEqual(LiveTVRecentStore(defaults: defaults, owner: { nil }).load(), [])
    }

    func testARowShowsTenChannelsOnEitherSideOfTheCurrentOne() throws {
        let items = (100..<150).map(channel)
        let middle = try XCTUnwrap(LiveTVPlayerRows.window(of: items, around: "125", offset: 0, reach: 10))
        XCTAssertEqual(middle.items.map(\.id), (115...135).map(String.init))
        XCTAssertTrue(middle.hasEarlier)

        let start = try XCTUnwrap(LiveTVPlayerRows.window(of: items, around: "102", offset: 0, reach: 10))
        XCTAssertEqual(start.items.first?.id, "100")
        XCTAssertFalse(start.hasEarlier)
        // The page itself begins further down the group.
        XCTAssertEqual(LiveTVPlayerRows.window(of: items, around: "102", offset: 40, reach: 10)?.hasEarlier, true)
        XCTAssertNil(LiveTVPlayerRows.window(of: items, around: "7", offset: 0, reach: 10))
    }

    func testALongSectionOfTheSideMenuHoldsTheNameInUseAndAWayToAll() {
        let few = (1...10).map { "Group \($0)" }
        let many = few + ["Group 11"]
        let names = { (all: [String], inUse: String?) in
            LiveTVListEntry.names(all, inUse: inUse, make: LiveTVListScope.group, more: .everyGroup)
        }
        XCTAssertEqual(names(few, nil).count, 10)
        XCTAssertEqual(names(many, nil), [.everyGroup])
        XCTAssertEqual(names(many, "Group 4"), [.scope(.group("Group 4")), .everyGroup])
        XCTAssertEqual(names([], nil), [])
    }

    func testTheTipGoesAfterThreeHoldsOrWhenItIsHidden() throws {
        let defaults = try defaults()
        let tip = LiveTVListTip(defaults: defaults, owner: { "server|a" })
        tip.noteHold()
        tip.noteHold()
        XCTAssertTrue(tip.isNeeded, "Two holds can be slow presses")
        tip.noteHold()
        XCTAssertFalse(tip.isNeeded)

        let other = LiveTVListTip(defaults: defaults, owner: { "server|b" })
        XCTAssertTrue(other.isNeeded)
        other.hide()
        XCTAssertFalse(other.isNeeded)
    }

    func testTheLiveTimelineCoversTheProgramAndAnEarlierPosition() {
        let now = Date(timeIntervalSince1970: 10_000)
        let program = (start: now.addingTimeInterval(-600), end: now.addingTimeInterval(1_200))
        var rewind = LiveTVRewind(start: 0, live: 1_800, position: 1_800, length: 1_800)

        let span = LiveTVSpan(rewind, program: program, now: now)
        XCTAssertEqual(span.start, 1_200)
        XCTAssertEqual(span.fraction(rewind.live), 1.0 / 3, accuracy: 0.001)
        XCTAssertEqual(span.fraction(0), 0)

        rewind.position = 900
        XCTAssertEqual(LiveTVSpan(rewind, program: program, now: now).start, 900, "The viewer went back past its start")
        XCTAssertEqual(LiveTVSpan(rewind, program: nil, now: now), LiveTVSpan(rewind, program: (now, now), now: now))
    }

    func testALongJumpCanBeTakenBackAndASkipCannot() {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        player.duration = 3_600
        player.currentTime = 100
        player.jumpToChapter(at: 110)
        XCTAssertNil(player.returnPoint)

        player.currentTime = 100
        player.jumpToChapter(at: 900)
        XCTAssertEqual(player.returnPoint, 100)
        player.goToReturnPoint()
        XCTAssertNil(player.returnPoint)
    }

    func testTheSleepTimerGoesOnWithWhatAnotherPlayerHadLeft() {
        let timer = SleepTimer()
        timer.start(seconds: 95)
        XCTAssertTrue(timer.isActive)
        XCTAssertEqual(timer.remainingSeconds, 95)
        XCTAssertEqual(timer.activePresetMinutes, 2)
        timer.cancel()
    }
}
#endif
