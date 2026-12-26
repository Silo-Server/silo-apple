import XCTest
@testable import Silo

final class TVMenuEntryFocusStateTests: XCTestCase {
    func testBackCancelsCallbackAlreadyQueuedAfterScrolling() {
        var state = TVMenuEntryFocusState()
        XCTAssertTrue(state.receive(1, menuOwnsFocus: false))
        let queued = state.pendingRequest!
        state.cancel()
        XCTAssertFalse(state.consume(queued))
        XCTAssertFalse(state.receive(1, menuOwnsFocus: false))
    }

    func testFreshSelectionSurvivesAnOlderQueuedCallback() {
        var state = TVMenuEntryFocusState()
        XCTAssertTrue(state.receive(1, menuOwnsFocus: false))
        state.cancel()
        XCTAssertTrue(state.receive(2, menuOwnsFocus: false))
        XCTAssertFalse(state.consume(1))
        XCTAssertTrue(state.consume(2))
        XCTAssertFalse(state.consume(2))
    }

    func testEntryArrivingWhileMenuOwnsFocusDoesNotReplayLater() {
        var state = TVMenuEntryFocusState()
        XCTAssertFalse(state.receive(1, menuOwnsFocus: true))
        XCTAssertFalse(state.receive(1, menuOwnsFocus: false))
        XCTAssertFalse(state.consume(1))
        XCTAssertTrue(state.receive(2, menuOwnsFocus: false))
    }

    func testNewRequestSupersedesUnfinishedScroll() {
        var state = TVMenuEntryFocusState()
        XCTAssertTrue(state.receive(1, menuOwnsFocus: false))
        XCTAssertTrue(state.receive(2, menuOwnsFocus: false))
        XCTAssertFalse(state.consume(1))
        XCTAssertTrue(state.consume(2))
    }

    func testInactiveRequestDoesNotClaimFocus() {
        var state = TVMenuEntryFocusState()
        XCTAssertFalse(state.receive(0, menuOwnsFocus: false))
        XCTAssertFalse(state.consume(0))
    }
}

#if os(tvOS)
final class TVLiveTVListingEntryTests: XCTestCase {
    func testCrossingAnOffAirRowKeepsTheBroadcastTimeInsteadOfTheSixHourMidpoint() throws {
        let start = Date(timeIntervalSince1970: 0)
        func minute(_ value: Int) -> Date { start.addingTimeInterval(Double(value * 60)) }
        func listing(_ channel: String, _ from: Int, _ to: Int) -> LiveTVGuideBlock {
            let show = LiveTVProgram(id: "\(channel)-\(from)", channelId: channel, startAt: minute(from),
                                     endAt: minute(to), title: "Movie")
            return LiveTVGuideBlock(channelId: channel, start: minute(from), end: minute(to), program: show)
        }
        let window = start..<minute(360)
        let gap = LiveTVGuideBlock(channelId: "8", start: start, end: window.upperBound, program: nil)
        let beacon = [listing("9", 0, 29), listing("9", 29, 89), listing("9", 89, 149), listing("9", 149, 209)]
        let movie = TVLiveTVTimeFocus(block: listing("7", 0, 180), previous: nil, now: minute(34))
        XCTAssertEqual(movie.target(in: beacon[...]), beacon[1].id)
        let current = TVLiveTVTimeFocus(block: gap, previous: movie, now: minute(34))
        XCTAssertEqual(current.target(in: beacon[...]), beacon[1].id)
        let next = TVLiveTVTimeFocus(block: listing("7", 105, 165), previous: current, now: minute(34))
        let later = TVLiveTVTimeFocus(block: gap, previous: next, now: minute(34))
        XCTAssertEqual(later.target(in: beacon[...]), beacon[2].id)
        XCTAssertNil(later.target(in: beacon[..<2]))
    }

    func testFilterHidingTheTuneRestoresTheSourceWhileFreshEntryStartsAtTheTop() {
        let items = [LiveTVChannel(id: "first", name: "First"), LiveTVChannel(id: "source", name: "Source")]
        let entry = TVLiveTVListingEntry(channelID: "hidden", previousID: "source")

        XCTAssertEqual(entry.destination(in: items + [LiveTVChannel(id: "hidden", name: "Tuned")]), 2)
        XCTAssertEqual(entry.destination(in: items), 1)
        XCTAssertEqual(entry.destination(in: [items[0]]), 0)
        XCTAssertEqual(TVLiveTVListingEntry.first.destination(in: items), 0)
        XCTAssertNil(entry.destination(in: [LiveTVChannel]()))
        // A channel that is gone leaves the viewer beside it, not at the top.
        XCTAssertEqual(TVLiveTVListingEntry(previousID: "gone", position: 1).destination(in: items), 1)
        XCTAssertEqual(TVLiveTVListingEntry(previousID: "gone", position: 9).destination(in: items), 1)
        // These two are the 301st and 302nd of a long list.
        XCTAssertEqual(TVLiveTVListingEntry(previousID: "gone", position: 301).destination(in: items, from: 300), 1)
        XCTAssertEqual(TVLiveTVListingEntry(previousID: "gone", position: 12).destination(in: items, from: 300), 0)
    }
}

final class TVTopMenuRootsTests: XCTestCase {
    private let movies = Library(id: 1, name: "Films", type: "movies", sortOrder: 0, posterUrl: nil)
    private let series = Library(id: 2, name: "Shows", type: "series", sortOrder: 1, posterUrl: nil)
    private let music = Library(id: 3, name: "Music", type: "music", sortOrder: 2, posterUrl: nil)
    private let audiobooks = Library(id: 4, name: "Books", type: "audiobooks", sortOrder: 3, posterUrl: nil)

    func testBarHasAFixedOrderWithATabPerAvailableLibraryType() {
        // Libraries arrive in server order; the bar order never follows it.
        XCTAssertEqual(
            TVRootDestination.visibleRoots(
                libraries: [audiobooks, music, series, movies],
                showAudiobooks: true
            ),
            [
                .home, .libraryType(.movies), .libraryType(.series), .libraryType(.music),
                .libraryType(.audiobooks), .recommendations, .calendar,
            ]
        )
    }

    func testAudiobooksTabIsOptIn() {
        XCTAssertEqual(
            TVRootDestination.visibleRoots(
                libraries: [movies, series, audiobooks],
                showAudiobooks: false
            ),
            [.home, .libraryType(.movies), .libraryType(.series), .recommendations, .calendar]
        )
    }

    func testLiveTVFollowsCalendarOnlyWhileTheProfileMayUseIt() {
        XCTAssertEqual(
            TVRootDestination.visibleRoots(libraries: [movies, series], showAudiobooks: false, liveTVEnabled: true),
            [.home, .libraryType(.movies), .libraryType(.series), .recommendations, .calendar, .liveTV]
        )
        XCTAssertFalse(
            TVRootDestination.visibleRoots(libraries: [movies, series], showAudiobooks: false).contains(.liveTV)
        )
    }

    func testOnlyTabsWithPagesOfTheirOwnToChooseHaveAnAnchoredMenu() {
        // On Now and Full Guide are views of one page, switched on the page.
        XCTAssertNil(TVRootDestination.liveTV.panel)
        XCTAssertEqual(TVRootDestination.recommendations.panel, .root(.recommendations))
        XCTAssertNil(TVRootDestination.home.panel)
        XCTAssertNil(TVRootDestination.calendar.panel)
    }

    func testTypeTabsNeedAMatchingLibrary() {
        XCTAssertEqual(
            TVRootDestination.visibleRoots(libraries: [], showAudiobooks: true),
            [.home, .recommendations, .calendar]
        )
        let mixed = Library(id: 5, name: "Everything", type: "mixed", sortOrder: 0, posterUrl: nil)
        XCTAssertEqual(
            TVRootDestination.visibleRoots(libraries: [mixed], showAudiobooks: false),
            [.home, .libraryType(.movies), .libraryType(.series), .recommendations, .calendar],
            "a mixed library belongs under both video tabs"
        )
    }
}
#endif
