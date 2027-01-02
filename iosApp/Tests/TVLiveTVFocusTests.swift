#if os(tvOS)
import SwiftUI
import XCTest
@testable import Silo

/// Where the focus engine really is when rows come or go around the viewer.
@MainActor
final class TVLiveTVFocusTests: XCTestCase {
    private let lineup = (0..<4000).map { LiveTVChannel(id: "c\($0)", number: String($0), name: "Station \($0)", favorite: true) }
    private var channels: [LiveTVChannel] = []
    private var offsets: [String] = []
    /// Holds a page back, so there is a moment to look at the screen before it.
    private var isSlow = false
    /// The server does not answer for the guide.
    private var guideFails = false
    /// The server says how long the list is.
    private var saysTotal = false
    /// The server is still checking what is on.
    private var isPartial = false
    /// The page on screen. It stays after its test until the next one takes its
    /// place: with no page in between, another window can become key and keep focus.
    private static var window: UIWindow?
    private var window: UIWindow? { Self.window }
    /// The app's own windows, whose page can take focus at any time. They stay
    /// out of it until the last test, so that it never goes there in between.
    private static var appWindows: [UIWindow] = []

    override func setUp() async throws { channels = lineup }
    override nonisolated class func tearDown() {
        MainActor.assumeIsolated {
            for window in appWindows { window.isUserInteractionEnabled = true }
            appWindows = []
            remove(window)
            window = nil
        }
        super.tearDown()
    }

    /// A window that is only hidden keeps its page alive behind later tests.
    private static func remove(_ window: UIWindow?) {
        window?.isHidden = true
        window?.rootViewController = nil
        window?.windowScene = nil
    }

    @Observable final class Shell {
        var focusRequest = 1
        var sections: [ResolvedSection] = []
        var rails: [LiveTVHomeRail] = []
        /// What the page tells the shell about the top bar.
        var barIsLocked = false
        var homeScope: LiveTVHomeScope?
        var menuHasFocus = false
        var libraryPlayerIsUp = false
    }
    private let shell = Shell()

    /// Sends focus where a test wants it, as the remote would.
    private final class Host: UIHostingController<AnyView> {
        var target: UIFocusItem?
        override var preferredFocusEnvironments: [UIFocusEnvironment] {
            target.map { [$0] } ?? super.preferredFocusEnvironments
        }
    }

    private struct Guide: View {
        let store: LiveTVStore
        let shell: Shell
        var body: some View {
            TVLiveTVGuideView(focusRequest: shell.focusRequest, onTopMenuFocusRequest: {}, store: store)
                .onPreferenceChange(TVPagePanelOpenKey.self) { shell.barIsLocked = $0 }
                .modifier(LiveTVStreamPresentation(store: store, waits: false))
        }
    }

    /// Any other page, where only a phone starts a channel.
    private struct OtherPage: View {
        let store: LiveTVStore
        let shell: Shell
        var body: some View {
            Button(String("Card")) {}
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(LiveTVStreamPresentation(store: store, waits: shell.libraryPlayerIsUp))
        }
    }

    private struct Home: View {
        let shell: Shell
        var body: some View {
            TVSkylineSectionFeed(sections: shell.sections, tvRails: shell.rails, focusRequest: shell.focusRequest,
                                 onTopMenuFocusRequest: {}, onItemTap: { _, _ in })
        }
    }

    /// When the programs of a channel start, in minutes, by its place in the lineup. One fills the guide otherwise.
    private var starts: (Int) -> [Double] = { _ in [0] }

    private func programs(on channel: LiveTVChannel, from start: Date, to end: Date) -> [LiveTVGuideCell] {
        let times = starts(Int(channel.number ?? "") ?? 0).map { start.addingTimeInterval($0 * 60) }.filter { $0 < end } + [end]
        return zip(times, times.dropFirst()).enumerated().map { index, time in
            LiveTVGuideCell(startAt: time.0, endAt: time.1, status: "program", program: LiveTVFixtures.program(
                index == 0 ? "p-" + channel.id : "p\(index)-" + channel.id, channelId: channel.id, start: time.0, end: time.1
            ))
        }
    }

    private func start(of listing: LiveTVListing?, cursor: String?, limit: Int, in list: [LiveTVChannel]) throws -> Int {
        var asked: [String: String] = [:]
        asked["cursor"] = cursor
        listing?.apply(to: &asked)
        offsets.append(asked["around"] ?? asked["cursor"] ?? asked["offset"] ?? "0")
        guard let id = asked["around"] else { return Int(asked["cursor"] ?? asked["offset"] ?? "") ?? 0 }
        guard let index = list.firstIndex(where: { $0.id == id }) else { throw LiveTVFixtures.notFound }
        return max(0, index - limit / 2)
    }

    private func makeStore(live: Bool = true) -> LiveTVStore {
        var service = LiveTVService.live
        service.supportsLive = { live }
        service.firstPage = { LiveTVChannelList(items: Array(self.channels.prefix(40)), page: .init(hasMore: true), lineupRevision: "1") }
        service.channels = { LiveTVChannelList(items: self.channels, lineupRevision: "1") }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "1") }
        service.readSettings = { LiveTVSettings() }
        service.refreshCapability = {}
        service.observeEvents = { _ in }
        service.setFavorite = { id, favorite in
            if let index = self.channels.firstIndex(where: { $0.id == id }) { self.channels[index].favorite = favorite }
        }
        service.program = { _ in throw LiveTVFixtures.notFound }
        service.onNowPage = { query in
            let list = query.favoritesOnly ? self.channels.filter(\.favorite) : self.channels
            if self.isSlow { try await Task.sleep(for: .seconds(1)) }
            let start = try self.start(of: query.listing, cursor: query.cursor, limit: query.limit, in: list)
            let items = list.dropFirst(start).prefix(query.limit)
            let end = start + items.count
            return LiveTVOnNowPage(items: items.map { LiveTVOnNowItem(channel: $0) },
                                   page: .init(hasMore: end < list.count, nextCursor: String(end)), position: .init(offset: start),
                                   lineupRevision: "1", serverTime: .now, timezone: "UTC", searchPartial: self.isPartial)
        }
        service.guidePage = { query in
            if self.isSlow { try await Task.sleep(for: .seconds(1)) }
            if self.guideFails { throw LiveTVFixtures.unreachable }
            let start = try self.start(of: query.listing, cursor: query.cursor, limit: query.limit, in: self.channels)
            let rows = self.channels.dropFirst(start).prefix(query.limit).map { channel in
                LiveTVGuideRow(channel: channel, cells: self.programs(on: channel, from: query.start, to: query.end))
            }
            let end = start + rows.count
            var page = LiveTVGuidePage(items: rows, page: .init(hasMore: end < self.channels.count, nextCursor: String(end)),
                                   lineupRevision: "1", start: query.start, end: query.end, serverTime: .now, timezone: "UTC",
                                   position: .init(offset: start, total: self.saysTotal ? self.channels.count : nil))
            page.searchPartial = self.isPartial
            return page
        }
        return LiveTVStore(service: service)
    }

    private func show(_ view: some View) throws {
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        let previous = Self.window
        for other in window.windowScene?.windows ?? []
        where other !== window && other !== previous && other.isUserInteractionEnabled {
            other.isUserInteractionEnabled = false
            Self.appWindows.append(other)
        }
        window.rootViewController = Host(rootView: AnyView(view
            .environment(AppRouter()).environmentObject(OverlayPrefsStore.shared).environment(\.scenePhase, .active)))
        window.windowLevel = .alert + 1
        // tvOS looks for something to focus once, as the window becomes key. A
        // page that isn't laid out by then, and asks for nothing, gets no focus.
        window.isHidden = false
        window.layoutIfNeeded()
        window.makeKeyAndVisible()
        Self.window = window
        Self.remove(previous)
    }

    private func wait(_ what: String, line: UInt = #line, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(ready(), what, line: line)
    }

    /// The focused control on screen, or nil when focus is nowhere to be seen.
    private var focusFrame: CGRect? {
        guard let window, let item = UIFocusSystem.focusSystem(for: window)?.focusedItem, isInWindow(item),
              let frame = frame(of: item) else { return nil }
        return window.bounds.intersects(frame) ? frame : nil
    }

    private func isInWindow(_ item: UIFocusItem) -> Bool {
        var place: UIFocusEnvironment? = item
        while let next = place, !(next is UIWindow) { place = next.parentFocusEnvironment }
        return place === window
    }

    private func frame(of item: UIFocusItem) -> CGRect? {
        guard let window, let container = item.parentFocusEnvironment?.focusItemContainer else { return nil }
        return container.coordinateSpace.convert(item.frame, to: window)
    }

    /// Waits until focus has stayed in one place for a while. A page still
    /// opening or scrolling takes focus back, or moves it, a moment later.
    private func waitUntilFocusRests(line: UInt = #line) async throws {
        var frame = focusFrame
        var since = ContinuousClock.now
        try await wait("Focus rests", line: line) {
            if self.focusFrame != frame { (frame, since) = (self.focusFrame, .now) }
            return frame != nil && ContinuousClock.now - since > .milliseconds(400)
        }
    }

    /// The page opens with focus on its controls and then moves it into the guide.
    private func waitUntilOnProgram(in store: LiveTVStore, line: UInt = #line) async throws {
        try await wait("The guide opens on a program", line: line) {
            // The controls are above the grid.
            self.focusFrame.map { $0.minY > 520 } == true && store.tvPlace?.onProgram == true
        }
    }

    /// Everything that focus could go to, on screen and just below it.
    private var targets: [(item: UIFocusItem, frame: CGRect)] {
        guard let window else { return [] }
        var seen = Set<ObjectIdentifier>()
        func items(in place: UIFocusEnvironment) -> [UIFocusItem] {
            guard seen.insert(ObjectIdentifier(place)).inserted, let container = place.focusItemContainer else { return [] }
            let area = container.coordinateSpace.convert(CGRect(x: 0, y: 0, width: 1920, height: 1600), from: window)
            return container.focusItems(in: area).flatMap { [$0] + items(in: $0) }
        }
        func visit(_ view: UIView) -> [UIFocusItem] { items(in: view) + view.subviews.flatMap(visit) }
        return visit(window).filter(\.canBecomeFocused).compactMap { item in frame(of: item).map { (item, $0) } }
    }

    /// Moves focus to a card further along its row, or to one of the next row.
    private func moveFocus(right cards: Int, inNextRow: Bool = false) async throws {
        try await waitUntilFocusRests()
        let start = try XCTUnwrap(focusFrame)
        let ahead = targets.filter { inNextRow ? $0.frame.minY > start.maxY : $0.frame.midX > start.midX + 10 }
            .sorted { $0.frame.midX < $1.frame.midX }
        let line = try XCTUnwrap(inNextRow ? ahead.map(\.frame.midY).min() : start.midY)
        var row: [(item: UIFocusItem, frame: CGRect)] = []
        for next in ahead where abs(next.frame.midY - line) < 60 {
            if row.last.map({ next.frame.midX - $0.frame.midX > 10 }) ?? true { row.append(next) }
        }
        try await moveFocus(to: XCTUnwrap(row.dropFirst(cards - 1).first))
    }

    private func moveFocus(to target: (item: UIFocusItem, frame: CGRect)) async throws {
        let host = try XCTUnwrap(window?.rootViewController as? Host)
        let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: host))
        host.target = target.item
        system.requestFocusUpdate(to: host)
        system.updateFocusIfNeeded()
        host.target = nil
        try await wait("Focus moved") { self.focusFrame.map { abs($0.midX - target.frame.midX) < 40 } == true }
        try await waitUntilFocusRests()
    }

    /// Moves focus to the first card of the row above.
    private func moveFocusUp() async throws {
        try await waitUntilFocusRests()
        let start = try XCTUnwrap(focusFrame)
        let above = targets.filter { $0.frame.minY > 150 && $0.frame.maxY < start.minY + 20 }
        let line = try XCTUnwrap(above.map(\.frame.midY).max())
        try await moveFocus(to: XCTUnwrap(above.filter { abs($0.frame.midY - line) < 60 }.min { $0.frame.minX < $1.frame.minX }))
    }

    private var canLeaveUpwards: Bool {
        guard let top = focusFrame?.minY else { return false }
        return targets.contains { $0.frame.midY < top }
    }

    func testRemovingAFavoriteMovesFocusToTheCardThatTookItsPlace() async throws {
        let store = makeStore()
        defer { store.reset() }
        store.selectTVView(.onNow)
        store.setFilter(.favorites)
        store.tvPlace = TVLiveTVListingEntry(previousID: "c9", position: 9)
        try show(Guide(store: store, shell: shell))
        try await wait("Focus enters where the viewer left") { store.tvPlace?.previousID == "c9" && self.focusFrame != nil }
        try await waitUntilFocusRests()
        let before = try XCTUnwrap(focusFrame)

        await store.setFavorite(channelId: "c9", favorite: false)
        try await wait("The next card takes focus") { store.tvPlace?.previousID == "c10" }
        try await waitUntilFocusRests()
        XCTAssertEqual(store.tvPlace?.previousID, "c10", "And keeps it")
        let after = try XCTUnwrap(focusFrame)
        XCTAssertEqual(after.midX, before.midX, accuracy: 40)
        XCTAssertEqual(after.midY, before.midY, accuracy: 40)
    }

    /// Focus waits on Clear while the server checks what is on. From there the
    /// viewer can go on, and nothing that is found takes them back.
    func testACheckThatEndsLeavesAViewerWhoWentToAnotherControl() async throws {
        for view in LiveTVGuideViewChoice.allCases {
            for found in [[], Array(lineup.prefix(3))] {
                let store = makeStore()
                defer { store.reset() }
                (channels, isPartial) = ([], true)
                store.selectTVView(view)
                store.setKind(.sports)
                try show(Guide(store: store, shell: shell))
                try await wait("\(view) is being checked") { store.isCheckingPrograms && self.focusFrame != nil }
                try await waitUntilFocusRests()
                let clear = try XCTUnwrap(focusFrame)
                let other = try XCTUnwrap(targets.filter { abs($0.frame.midY - clear.midY) < 20 && $0.frame.minX > clear.maxX }
                    .min { $0.frame.minX < $1.frame.minX })
                try await moveFocus(to: other)
                let before = try XCTUnwrap(focusFrame)

                (channels, isPartial) = (found, false)
                try await wait("\(view) has its answer") {
                    !store.isCheckingPrograms && (view == .onNow ? store.onNow?.items.count : store.guide?.rows.count) == found.count
                }
                try await Task.sleep(for: .milliseconds(700))
                XCTAssertEqual(try XCTUnwrap(focusFrame).midX, before.midX, accuracy: 4, "\(view), \(found.count) found")
                XCTAssertEqual(try XCTUnwrap(focusFrame).midY, before.midY, accuracy: 4, "\(view), \(found.count) found")
            }
        }
    }

    func testListsOpenFarDownAndGrowUpwardsUnderTheFocusedRow() async throws {
        for view in LiveTVGuideViewChoice.allCases {
            let store = makeStore()
            defer { store.reset() }
            offsets = []
            store.selectTVView(view)
            store.tvPlace = TVLiveTVListingEntry(previousID: "c1700", position: 1700)
            try show(Guide(store: store, shell: shell))
            func first() -> Int? { view == .onNow ? store.onNow?.startOffset : store.guide?.startOffset }
            func count() -> Int? { view == .onNow ? store.onNow?.items.count : store.guide?.rows.count }
            // A dozen rows of cards are more than the half page above the viewer.
            let start = view == .onNow ? 1644 : 1680
            try await wait("\(view) opens there") { store.tvPlace?.previousID == "c1700" && self.focusFrame != nil && first() == start }
            XCTAssertEqual(offsets.first, "c1700")
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertEqual(first(), start, "\(view) reads nothing more until focus nears the top")
            XCTAssertLessThanOrEqual(offsets.count, 3, "Not every row before it")

            // A few rows from the top of what was read.
            isSlow = true
            let index = view == .onNow ? 20 : 8, rows = try XCTUnwrap(count())
            store.tvPlace = TVLiveTVListingEntry(previousID: "c\(start + index)", position: start + index)
            shell.focusRequest += 1
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertEqual(first(), start)
            let before = try XCTUnwrap(focusFrame, "\(view)")
            try await wait("\(view) asks for earlier rows") { first() == start - 36 }
            try await Task.sleep(for: .milliseconds(500))
            isSlow = false
            XCTAssertEqual(count(), rows + 36)
            XCTAssertEqual(store.tvPlace?.previousID, "c\(start + index)", "\(view) keeps the viewer's row")
            let after = try XCTUnwrap(focusFrame, "\(view)")
            XCTAssertEqual(after.midX, before.midX, accuracy: 4, "\(view)")
            XCTAssertEqual(after.midY, before.midY, accuracy: 4, "\(view)")
        }
    }

    func testUpStaysInTheListWhileTheRowsAboveAreRead() async throws {
        for view in LiveTVGuideViewChoice.allCases {
            let store = makeStore()
            defer { store.reset() }
            store.selectTVView(view)
            store.tvPlace = TVLiveTVListingEntry(previousID: "c1700", position: 1700)
            try show(Guide(store: store, shell: shell))
            func first() -> Int { (view == .onNow ? store.onNow?.startOffset : store.guide?.startOffset) ?? 0 }
            try await wait("\(view) opens there") { store.tvPlace?.previousID == "c1700" && self.focusFrame != nil && first() > 0 }
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertFalse(shell.barIsLocked, "\(view)")

            // The first row read so far, as after a held Up.
            isSlow = true
            let start = first()
            store.tvPlace = TVLiveTVListingEntry(previousID: "c\(start)", position: start)
            shell.focusRequest += 1
            try await wait("\(view) reads the rows above") { store.tvPlace?.previousID == "c\(start)" && store.loadingMore.contains(view) }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(first(), start)
            XCTAssertFalse(canLeaveUpwards, "\(view) has nothing above its first row for now")
            XCTAssertTrue(shell.barIsLocked, "\(view)")

            try await wait("\(view) has the rows above") { first() < start && store.loadingMore.isEmpty }
            isSlow = false
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertEqual(store.tvPlace?.previousID, "c\(start)", "\(view) keeps the viewer's row")
            XCTAssertNotNil(focusFrame, "\(view) shows it")
            XCTAssertTrue(canLeaveUpwards, "\(view)")
            XCTAssertFalse(shell.barIsLocked, "\(view)")
        }
    }

    func testTheViewSwitchComesFirstAndStaysInPlace() async throws {
        var places: [CGRect] = []
        for view in LiveTVGuideViewChoice.allCases {
            let store = makeStore()
            defer { store.reset() }
            store.selectTVView(view)
            try show(Guide(store: store, shell: shell))
            try await wait("\(view) opens in its list") { store.tvPlace != nil && self.focusFrame != nil }
            try await Task.sleep(for: .milliseconds(600))
            let top = try XCTUnwrap(targets.map(\.frame.midY).min())
            let first = try XCTUnwrap(targets.map(\.frame).filter { abs($0.midY - top) < 20 }.min { $0.minX < $1.minX })
            XCTAssertLessThan(first.maxY, try XCTUnwrap(focusFrame).minY, "\(view)")
            places.append(first)
        }
        XCTAssertEqual(places[0].minX, places[1].minX, accuracy: 1)
        XCTAssertEqual(places[0].midY, places[1].midY, accuracy: 1)
        XCTAssertEqual(places[0].width, places[1].width, accuracy: 1)
    }

    func testTheGuideOpensOnTheChannelUnlessTheViewerWasOnAProgram() async throws {
        for onProgram in [false, true] {
            let store = makeStore()
            defer { store.reset() }
            store.selectTVView(.fullGuide)
            store.tvPlace = TVLiveTVListingEntry(previousID: "c9", position: 9, onProgram: onProgram)
            try show(Guide(store: store, shell: shell))
            try await wait("The guide opens") { self.focusFrame != nil && store.guide != nil }
            try await Task.sleep(for: .milliseconds(900))
            XCTAssertEqual(store.tvPlace?.previousID, "c9")
            XCTAssertEqual(store.tvPlace?.onProgram, onProgram)
            XCTAssertEqual(try XCTUnwrap(focusFrame).minX < 200, !onProgram)
        }
    }

    /// Back and the Guide button close the channel. Focus goes to it, also when
    /// it is not the one the viewer opened, near it or far down the lineup.
    func testLeavingThePlayerReturnsToTheChannelThatWasOn() async throws {
        let remembered = LiveTVGuideViewChoice.remembered()
        defer { remembered.remember() }
        for (view, last, withGuideButton) in [(LiveTVGuideViewChoice.fullGuide, 30, false), (.fullGuide, 33, false), (.onNow, 33, false),
                                              (.onNow, 1700, false), (.fullGuide, 33, true), (.onNow, 33, true)] {
            let place = "\(view), channel \(last), Guide button: \(withGuideButton)"
            let store = makeStore()
            defer { store.reset() }
            store.selectTVView(view)
            store.tvPlace = TVLiveTVListingEntry(previousID: "c30", position: 30)
            try show(Guide(store: store, shell: shell))
            try await wait("\(place): the list opens") { self.focusFrame != nil && store.tvPlace?.previousID == "c30" }
            try await Task.sleep(for: .milliseconds(900))
            for index in Set([30, last]).sorted() {
                var channel = lineup[index]
                channel.mode = "live"
                store.stream.tune(channel, store: store)
                try await wait("\(place): the player opens") { store.stream.coverPresented && store.returnChannelID == channel.id }
            }
            try await Task.sleep(for: .milliseconds(900))

            if withGuideButton { store.requestFullGuide(channelID: "c\(last)") } else { store.stream.expanded = false }
            XCTAssertNil(store.stream.channel, place)
            try await wait("\(place): the player closes") { !store.stream.coverPresented }
            try await wait("\(place): focus is on its channel") { store.tvPlace?.previousID == "c\(last)" }
            try await Task.sleep(for: .milliseconds(900))
            XCTAssertEqual(store.tvPlace?.previousID, "c\(last)", place)
            XCTAssertEqual(store.tvGuideView, withGuideButton ? .fullGuide : view, place)
            XCTAssertNil(store.stream.channel, place)
            XCTAssertGreaterThan(try XCTUnwrap(focusFrame, place).midY, 300, "\(place): a channel, not a control above the list")
            // Far down, earlier rows arrive above the card meanwhile.
            if store.tvGuideView == .onNow, last == 33 {
                try await moveFocus(right: 1)
                XCTAssertEqual(store.tvPlace?.previousID, "c\(last + 1)", "The page still hears where focus goes")
            }
            window?.isHidden = true
        }
    }

    /// A phone can start one while the player still closes for the last.
    func testAChannelStartedWhileThePlayerClosesStaysOn() async throws {
        for delay in [0, 100, 200, 300, 400, 500, 700] {
            let store = makeStore()
            defer { store.reset() }
            store.selectTVView(.fullGuide)
            try show(Guide(store: store, shell: shell))
            try await wait("The guide opens") { self.focusFrame != nil && store.tvPlace != nil }
            var one = lineup[2], two = lineup[3]
            one.mode = "live"
            two.mode = "live"
            store.stream.tune(one, store: store)
            try await wait("The player opens") { store.stream.coverPresented }
            try await Task.sleep(for: .milliseconds(900))

            store.stream.stop()
            try await Task.sleep(for: .milliseconds(delay))
            store.stream.tune(two, store: store)
            // The old player goes, then the new one comes.
            try await Task.sleep(for: .milliseconds(2500))
            XCTAssertEqual(store.stream.channel?.id, two.id, "\(delay) ms")
            XCTAssertTrue(store.stream.coverPresented, "\(delay) ms: its player is on screen")
            XCTAssertNotNil(window?.rootViewController?.presentedViewController, "\(delay) ms")
            store.stream.expanded = false
            try await wait("\(delay) ms: that one closes too") { !store.stream.coverPresented && store.stream.channel == nil }
            window?.isHidden = true
        }
    }

    func testAPhonesChannelOpensOverAnyPageOnceTheFilmsPlayerIsGone() async throws {
        let store = makeStore()
        defer { store.reset(); shell.libraryPlayerIsUp = false }
        shell.libraryPlayerIsUp = true
        try show(OtherPage(store: store, shell: shell))
        try await wait("The page opens") { self.focusFrame != nil }
        var one = lineup[2]
        one.mode = "live"
        store.stream.tune(one, store: store, requestID: "request")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(store.stream.coverPresented)
        XCTAssertEqual(store.stream.channel?.id, one.id, "Nothing ends it meanwhile")
        shell.libraryPlayerIsUp = false
        try await wait("The player opens") { store.stream.coverPresented }
        try await Task.sleep(for: .milliseconds(900))
        store.stream.stop()
        try await wait("The player closes") { !store.stream.coverPresented }
        try await wait("The page has focus again") { self.focusFrame != nil }
    }

    /// The player of the last channel is gone and the next has none yet, so no player hears it.
    func testAStopBetweenTwoPlayersEndsAScheduledChannel() async throws {
        let store = makeStore()
        defer { store.reset() }
        store.selectTVView(.fullGuide)
        try show(Guide(store: store, shell: shell))
        try await wait("The guide opens") { self.focusFrame != nil && store.tvPlace != nil }
        var one = lineup[2], two = lineup[3]
        one.mode = "live"
        two.mode = "scheduled"
        store.stream.tune(one, store: store)
        try await wait("The player opens") { store.stream.coverPresented }
        try await Task.sleep(for: .milliseconds(900))

        store.stream.stop()
        store.stream.tune(two, store: store)
        try await wait("It opens while the last player closes") { store.stream.scheduled != nil }
        XCTAssertTrue(store.stream.coverPresented)
        let model = try XCTUnwrap(store.stream.scheduled?.model)
        let gone = expectation(description: "The last player is gone")
        withObservationTracking { _ = store.stream.coverPresented } onChange: {
            MainActor.assumeIsolated {
                model.remoteDismissToken = UUID()
                gone.fulfill()
            }
        }
        await fulfillment(of: [gone], timeout: 6)
        try await wait("The channel ends") { store.stream.channel == nil }
        try await wait("No player stays") { !store.stream.coverPresented }
    }

    func testTheNextChannelIsEnteredAtTheTimeTheViewerIsAt() async throws {
        starts = { Array(stride(from: 0, to: 360, by: $0.isMultiple(of: 2) ? 25 : 40)) }
        let store = makeStore()
        defer { store.reset() }
        store.selectTVView(.fullGuide)
        let time = LiveTVGuideLoader.windowStart(now: .now).addingTimeInterval(85 * 60)
        store.tvPlace = TVLiveTVListingEntry(previousID: "c9", time: time, position: 9)
        try show(Guide(store: store, shell: shell))
        try await waitUntilOnProgram(in: store)
        try await Task.sleep(for: .milliseconds(900))
        let program = try XCTUnwrap(focusFrame)
        // A program that is not on at that time would have changed it.
        XCTAssertEqual(store.tvPlace?.time, time)
        // 80 to 120 minutes, at nine points a minute.
        XCTAssertEqual(program.width, 40 * 9 - 6, accuracy: 1)
        let viewed = program.minX - 3 + 5 * 9

        let cells = targets.map(\.frame).filter { $0.minY > 520 }
        for row in [cells.filter { $0.minY > program.maxY }, cells.filter { $0.maxY < program.minY }] {
            XCTAssertFalse(row.isEmpty)
            XCTAssertTrue(row.allSatisfy { $0.minX > 480 && $0.minX <= viewed && viewed < $0.maxX + 6 }, "\(row)")
        }
        XCTAssertEqual(cells.filter { $0.minX < 200 }.map(\.midY), [program.midY], "Left leads to its own channel")
    }

    func testARightToLeftGuideIsTheMirrorImage() async throws {
        starts = { Array(stride(from: 0, to: 360, by: $0.isMultiple(of: 2) ? 25 : 40)) }
        for minutes in [10.0, 200, 350] {
            var frames: [CGRect] = []
            for direction in [LayoutDirection.leftToRight, .rightToLeft] {
                let store = makeStore()
                defer { store.reset() }
                store.selectTVView(.fullGuide)
                let time = LiveTVGuideLoader.windowStart(now: .now).addingTimeInterval(minutes * 60)
                store.tvPlace = TVLiveTVListingEntry(previousID: "c9", time: time, position: 9)
                try show(Guide(store: store, shell: shell).environment(\.layoutDirection, direction))
                try await waitUntilOnProgram(in: store)
                try await Task.sleep(for: .milliseconds(1500))
                frames.append(try XCTUnwrap(focusFrame))
            }
            XCTAssertGreaterThan(frames[0].minX, 480, "A program, not its channel")
            XCTAssertEqual(frames[1].maxX, 1920 - frames[0].minX, accuracy: 2, "\(minutes) minutes in")
            XCTAssertEqual(frames[1].width, frames[0].width, accuracy: 1)
            XCTAssertEqual(frames[1].minY, frames[0].minY, accuracy: 1)
        }
    }

    /// It is drawn narrower than the gap between two programs.
    func testAProgramOfSecondsIsOnTheWayToTheNextChannel() async throws {
        starts = { _ in [0, 0.5] }
        let store = makeStore()
        defer { store.reset() }
        store.selectTVView(.fullGuide)
        let time = LiveTVGuideLoader.windowStart(now: .now).addingTimeInterval(15)
        store.tvPlace = TVLiveTVListingEntry(previousID: "c9", time: time, position: 9)
        try show(Guide(store: store, shell: shell))
        try await waitUntilOnProgram(in: store)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertLessThan(try XCTUnwrap(focusFrame).width, 2)
        try await moveFocus(right: 1, inNextRow: true)
        XCTAssertEqual(store.tvPlace?.previousID, "c10")
        XCTAssertLessThan(try XCTUnwrap(focusFrame).width, 2)
    }

    /// The clock moves the guide on while a long program that has focus stays.
    func testDownLeadsToTheNextChannelAfterTheGuideMovedPastTheViewersTime() async throws {
        let store = makeStore()
        defer { store.reset() }
        store.selectTVView(.fullGuide)
        store.tvPlace = TVLiveTVListingEntry(previousID: "c9", position: 9, onProgram: true)
        try show(Guide(store: store, shell: shell))
        try await wait("The guide opens") { self.focusFrame != nil && store.guide != nil }
        try await Task.sleep(for: .milliseconds(900))
        let start = try XCTUnwrap(store.guide?.start)

        store.shiftWindow(by: LiveTVGuideLoader.step)
        try await wait("The guide moves on") { store.guide?.start == start.addingTimeInterval(LiveTVGuideLoader.step) }
        try await Task.sleep(for: .milliseconds(500))
        let program = try XCTUnwrap(focusFrame)
        XCTAssertGreaterThan(program.minX, 480, "Focus stays on the program")
        XCTAssertTrue(targets.contains { $0.frame.minX > 480 && $0.frame.minY > program.maxY })
    }

    /// A held arrow ends where the list does, so the list is as long as the
    /// lineup. Focus can come to rest on a row that is still being read.
    func testAHeldArrowHasTheWholeLineupAndLandsOnRowsStillBeingRead() async throws {
        saysTotal = true
        let store = makeStore()
        defer { store.reset() }
        store.selectTVView(.fullGuide)
        try show(Guide(store: store, shell: shell))
        try await wait("The guide opens") { store.tvPlace?.previousID == "c0" && (self.focusFrame?.minY ?? 0) > 450 }
        try await waitUntilFocusRests()
        func lists(in view: UIView) -> [UIScrollView] {
            ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(lists)
        }
        let height = CGFloat(channels.count) * TVLiveTVGuideGrid.rowHeight
        let list = try XCTUnwrap(lists(in: XCTUnwrap(window)).first { !($0 is UICollectionView) && $0.contentSize.height >= height })

        isSlow = true
        list.contentOffset.y = 1000 * TVLiveTVGuideGrid.rowHeight
        try await Task.sleep(for: .milliseconds(100))
        let row = try XCTUnwrap(targets.first { $0.frame.minY > 600 && $0.frame.width > 1000 }, "A row to land on")
        // The list scrolls a little to give the row with focus more room.
        let place = row.frame.midY + list.contentOffset.y
        try await moveFocus(to: row)
        try await wait("The rows there are read") { store.guide?.row(for: "c1004") != nil }
        XCTAssertLessThan(try XCTUnwrap(store.guide).rows.count, 200, "Not every row on the way")
        try await wait("Its channel has focus") { (self.focusFrame?.width ?? 2000) < 400 }
        try await waitUntilFocusRests()
        XCTAssertEqual(try XCTUnwrap(focusFrame).midY + list.contentOffset.y, place, accuracy: 4)
        XCTAssertTrue((1000..<1010).contains(try XCTUnwrap(store.tvPlace).position))
    }

    /// Back to the switch and Guide, while the rows a held arrow ended at are read.
    func testGuideStartsOverWhileRowsFarDownAreRead() async throws {
        saysTotal = true
        let store = makeStore()
        defer { store.reset() }
        store.showGuide()
        try await wait("The guide opens") { store.guideLoad == .loaded && store.guide?.rows.count == 40 }
        isSlow = true
        store.guideShows(1000..<1010)
        try await Task.sleep(for: .milliseconds(200))
        store.resetGuide()
        try await wait("Both reads end") { store.guideLoad == .loaded && store.loadingMore.isEmpty }
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(store.guide?.rows.first?.id, "c0")
    }

    func testTheRowsOnScreenGoOnWhenTheTopOfTheGuideCannotBeRead() async throws {
        saysTotal = true
        let store = makeStore()
        defer { store.reset() }
        store.resumeTVListing(.fullGuide, at: "c1700")
        try await wait("The guide opens far down") { store.guideLoad == .loaded && store.guide?.startOffset == 1680 }
        guideFails = true
        store.resetGuide()
        try await wait("The read fails") { store.guideLoad == .failed }
        guideFails = false
        store.loadMore(.fullGuide)
        try await wait("More rows are read") { store.guide?.rows.count == 80 }
        store.resetGuide()
        try await wait("Guide asks again") { store.guide?.startOffset == 0 && store.guideLoad == .loaded }
    }

    func testOnNowStartsOverAtTheFirstCard() async throws {
        let store = makeStore()
        defer { store.reset() }
        store.selectTVView(.onNow)
        store.tvPlace = TVLiveTVListingEntry(previousID: "c1700", position: 1700)
        try show(Guide(store: store, shell: shell))
        try await wait("The cards open far down") { store.tvPlace?.previousID == "c1700" && self.focusFrame != nil }
        try await waitUntilFocusRests()
        // What the On Now button does.
        store.resetOnNow()
        shell.focusRequest += 1
        try await wait("The first card has focus") { store.tvPlace?.previousID == "c0" && self.focusFrame != nil }
        try await waitUntilFocusRests()
        XCTAssertEqual(store.onNow?.startOffset, 0)
        let first = try XCTUnwrap(focusFrame)
        XCTAssertLessThan(first.minX, 200)
        XCTAssertLessThan(first.minY, 400, "At the top of the page")

        // Further down the same page, it goes back up.
        try await moveFocus(right: 1, inNextRow: true)
        try await moveFocus(right: 1, inNextRow: true)
        XCTAssertNotEqual(store.tvPlace?.previousID, "c0")
        store.resetOnNow()
        shell.focusRequest += 1
        try await wait("The first card has it again") { store.tvPlace?.previousID == "c0" }
        try await waitUntilFocusRests()
        XCTAssertEqual(try XCTUnwrap(focusFrame).minY, first.minY, accuracy: 4)
    }

    func testUpStaysInThePlayersListWhileTheRowsAboveAreRead() async throws {
        let store = makeStore()
        defer { store.reset() }
        store.resumeTVListing(.onNow, at: "c1700")
        try await wait("The list opens far down") { store.onNow?.startOffset == 1680 }
        isSlow = true
        try show(LiveTVChannelBrowser(store: store, channelID: "c1680", select: { _ in }))
        try await wait("The rows above are read") { self.focusFrame != nil && store.loadingMore.contains(.onNow) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(store.onNow?.startOffset, 1680)
        XCTAssertGreaterThan(try XCTUnwrap(focusFrame).width, 500, "A channel, not the edge of the side menu")
        XCTAssertFalse(canLeaveUpwards)
        try await wait("They arrive") { store.onNow?.startOffset == 1644 }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertGreaterThan(try XCTUnwrap(focusFrame).width, 500)
        XCTAssertTrue(canLeaveUpwards)
    }

    func testThePlayersListGrowsUpwardsUnderTheFocusedRow() async throws {
        let store = makeStore()
        defer { store.reset() }
        store.resumeTVListing(.onNow, at: "c1700")
        try await wait("The list opens far down") { store.onNow?.startOffset == 1680 }
        // Eight rows from the top of what was read.
        isSlow = true
        try show(LiveTVChannelBrowser(store: store, channelID: "c1688", select: { _ in }))
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(store.onNow?.startOffset, 1680)
        let before = try XCTUnwrap(focusFrame)
        try await wait("Earlier rows arrive") { store.onNow?.startOffset == 1644 }
        try await Task.sleep(for: .seconds(2))
        let after = try XCTUnwrap(focusFrame)
        XCTAssertEqual(after.midY, before.midY, accuracy: 4)
        XCTAssertGreaterThan(after.width, 500, "A channel, not the edge of the side menu")
        XCTAssertEqual(store.onNow?.startOffset, 1644, "One page for one visit to the top")
    }

    /// Many programs of one kind can start at once. Their cards push the one
    /// with focus so far down that the grid unloads it.
    func testManyCardsThatJoinAboveLeaveFocusOnItsChannel() async throws {
        for added in [1, 8, 12, 19] {
            channels = Array(lineup[20..<60])
            let store = makeStore()
            defer { store.reset() }
            store.selectTVView(.onNow)
            store.setKind(.sports)
            store.tvPlace = TVLiveTVListingEntry(previousID: "c27", position: 7)
            try show(Guide(store: store, shell: shell))
            try await wait("The list opens") { store.tvPlace?.previousID == "c27" && (self.focusFrame?.minY ?? 0) > 280 }
            try await waitUntilFocusRests()

            channels = Array(lineup[(20 - added)..<60])
            store.cameToFront()
            try await wait("They join") { store.onNow?.items.first?.id == "c\(20 - added)" }
            try await Task.sleep(for: .milliseconds(900))
            XCTAssertEqual(store.tvPlace?.previousID, "c27", "\(added) joined")
            XCTAssertGreaterThan(try XCTUnwrap(focusFrame).minY, 280, "\(added) joined, and focus is on a card on screen")
            let column = CGFloat((7 + added) % 4)
            XCTAssertEqual(try XCTUnwrap(focusFrame).minX, 172 + column * 399.5, accuracy: 4, "\(added) joined, and focus is on that card")
        }
    }

    /// The player's list of one kind can empty and fill by itself. Focus stays in
    /// its column: on the side menu's edge it would open the menu.
    func testThePlayersListThatEmptiesAndFillsLeavesTheSideMenuClosed() async throws {
        channels = Array(lineup.prefix(5))
        let store = makeStore()
        defer { store.reset() }
        store.openPlayerList(at: "c2", filter: .all)
        try show(LiveTVChannelBrowser(store: store, channelID: "c2", select: { _ in }))
        try await wait("The list opens") { (self.focusFrame?.width ?? 0) > 500 }

        channels = []
        store.setKind(.sports)
        try await wait("Nothing is on") { store.onNow?.items.isEmpty == true && (self.focusFrame?.width ?? 999) < 500 }
        try await waitUntilFocusRests()
        XCTAssertFalse(isMenuOpen, "It empties")

        channels = Array(lineup.prefix(5))
        store.cameToFront()
        try await wait("Channels join") { store.onNow?.items.count == 5 }
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertFalse(isMenuOpen, "It fills")
        XCTAssertGreaterThan(try XCTUnwrap(focusFrame).width, 500, "On a channel")
    }

    /// The viewer is in the search field meanwhile, and goes on to the menu.
    func testTheSideMenuOpensAfterASearchThatEmptiedAndFilled() async throws {
        channels = Array(lineup.prefix(5))
        let store = makeStore()
        defer { store.reset() }
        store.stream.listChoice = LiveTVListChoice(search: "Station")
        defer { store.stream.listChoice = nil }
        try show(LiveTVChannelBrowser(store: store, channelID: "c2", select: { _ in }))
        try await wait("The list opens") { (self.focusFrame?.width ?? 0) > 500 && store.onNow?.items.count == 5 }
        try await waitUntilFocusRests()
        let field = try XCTUnwrap(targets.filter { $0.frame.width > 300 }.min { $0.frame.minY < $1.frame.minY })
        if abs(try XCTUnwrap(focusFrame).midY - field.frame.midY) > 4 { try await moveFocus(to: field) }
        XCTAssertNotNil(edgeOfMenu, "\(targets.map(\.frame))")

        channels = []
        store.cameToFront()
        try await wait("Nothing is found") { store.onNow?.items.isEmpty == true }
        channels = Array(lineup.prefix(5))
        store.cameToFront()
        try await wait("Channels join") { store.onNow?.items.count == 5 }
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertNotNil(edgeOfMenu, "Left leads to the menu: \(targets.map(\.frame))")
    }

    /// The guide was left on one type, and the server still checks what is on.
    func testATypeStaysWhenTheCheckFindsTheChannelFarDown() async throws {
        channels = []
        isPartial = true
        let store = makeStore()
        defer { store.reset() }
        store.setKind(.sports)
        try show(LiveTVChannelBrowser(store: store, channelID: "c200", select: { _ in }))
        try await wait("The server is checking") { store.isCheckingPrograms }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(store.listing.kind, .sports)

        channels = lineup
        isPartial = false
        store.cameToFront()
        try await wait("The list opens at the channel") { store.onNow?.item(for: "c200") != nil }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(store.listing.kind, .sports)
        XCTAssertNotNil(store.onNow?.item(for: "c200"))
    }

    func testAChannelOfAnEarlierLineupIsNotTakenForRecent() async throws {
        let store = makeStore()
        defer { store.reset() }
        store.openPlayerList(at: "c2", filter: .all)
        try await wait("The list is read") { store.onNow?.item(for: "c2") != nil }
        XCTAssertNotNil(store.currentItem(for: "c2", at: store.serverNow))
        XCTAssertNotNil(store.currentItem(for: "c2", at: store.serverNow, lineup: "1"))
        XCTAssertNil(store.currentItem(for: "c2", at: store.serverNow, lineup: "2"))
    }

    private var edgeOfMenu: (item: UIFocusItem, frame: CGRect)? {
        targets.first { abs($0.frame.width - LiveTVChannelBrowser.railWidth) < 5 && $0.frame.height > 500 }
    }

    /// The menu of the player's list shows four rows or more when it is open.
    private var isMenuOpen: Bool {
        targets.filter { abs($0.frame.width - (LiveTVChannelBrowser.wideRailWidth - 32)) < 1 }.count > 3
    }

    /// Without live channels the bar has no Clear. Focus waits on the filter.
    func testAListThatArrivesLeavesAViewerWhoWentAlongTheLibraryBar() async throws {
        for view in LiveTVGuideViewChoice.allCases {
            channels = Array(lineup.prefix(5))
            let store = makeStore(live: false)
            defer { store.reset() }
            store.selectTVView(view)
            try show(Guide(store: store, shell: shell))
            try await wait("\(view) opens") { (self.focusFrame?.minY ?? 0) > 280 }
            try await waitUntilFocusRests()
            isSlow = true
            defer { isSlow = false }
            store.setKind(.sports)
            shell.focusRequest += 1
            try await wait("Focus waits in the bar") { (self.focusFrame?.maxY ?? 999) < 280 }
            try await Task.sleep(for: .milliseconds(150))
            let here = try XCTUnwrap(focusFrame)
            let next = try XCTUnwrap(targets.filter { abs($0.frame.midY - here.midY) < 20 && $0.frame.minX > here.maxX }
                .min { $0.frame.minX < $1.frame.minX })
            try await moveFocus(to: next)
            let before = try XCTUnwrap(focusFrame)
            XCTAssertLessThan(before.maxY, 280, "\(view) is still being read")
            try await Task.sleep(for: .milliseconds(1800))
            XCTAssertEqual(try XCTUnwrap(focusFrame).midX, before.midX, accuracy: 4, "\(view)")
            XCTAssertEqual(try XCTUnwrap(focusFrame).midY, before.midY, accuracy: 4, "\(view)")
        }
    }

    private func section(_ id: String) throws -> ResolvedSection { try section(id, cards: 8) }

    private func section(_ id: String, cards: Int) throws -> ResolvedSection {
        let items = (0..<cards).map { #"{"content_id":"\#(id)-\#($0)","type":"movie","title":"Movie \#($0)"}"# }.joined(separator: ",")
        return try HTTPClient.makeJSONDecoder().decode(ResolvedSection.self, from: Data(
            #"{"id":"\#(id)","section_type":"movies","title":"\#(id)","items":[\#(items)]}"#.utf8))
    }

    private func onNowRail(_ id: String = "f", channels: Int = 8) -> LiveTVHomeRail {
        LiveTVHomeRail(
            row: LiveTVHomeRow(id: id, title: "Picks", source: "favorites", itemLimit: 8, hidden: false, available: true),
            destination: LiveTVHomeDestination(favoritesOnly: true),
            items: lineup.prefix(channels).map { LiveTVOnNowItem(channel: $0) }, timeZone: .gmt, clockOffset: 0,
            refreshAt: .now.addingTimeInterval(300)
        )
    }

    func testALateRowOnHomeLeavesTheFocusedCardWhereItIs() async throws {
        shell.sections = try ["one", "two", "three"].map(section)
        try show(Home(shell: shell))
        try await wait("Home takes focus") { self.focusFrame != nil }
        // Longer than a page that has only just opened.
        try await Task.sleep(for: .seconds(TVFeedRowChange.entryLimit + 0.5))
        let before = try XCTUnwrap(focusFrame)

        shell.rails = [onNowRail()]
        try await Task.sleep(for: .seconds(1))
        let after = try XCTUnwrap(focusFrame)
        XCTAssertEqual(after.midY, before.midY, accuracy: 4)
        XCTAssertEqual(after.size.width, before.size.width, accuracy: 4, "The same card, not one of the new row")
    }

    func testRemovingTheTopRowLeavesTheFocusedCardOfTheNextOne() async throws {
        shell.sections = try ["one", "two", "three"].map(section)
        shell.rails = [onNowRail()]
        try show(Home(shell: shell))
        try await wait("Home takes focus on a channel") { self.focusFrame.map { abs($0.width - 380) < 4 } == true }
        try await moveFocus(right: 4, inNextRow: true)
        let before = try XCTUnwrap(focusFrame)
        XCTAssertLessThan(before.width, 200, "A poster of the row below")

        shell.rails = []
        try await Task.sleep(for: .seconds(1))
        let after = try XCTUnwrap(focusFrame)
        XCTAssertEqual(after.midX, before.midX, accuracy: 4, "The same card, not the first one")
        XCTAssertEqual(after.midY, before.midY, accuracy: 4)
    }

    func testAChannelKeepsFocusWhenItsRowBecomesFirst() async throws {
        // A poster row fills the viewport, so a lazy channel row below
        // it may not have any focus targets yet. Enter the channel first
        // and let a late section arrive above it, then remove that section.
        shell.sections = try ["two", "three"].map(section)
        var rail = onNowRail()
        rail.row.after = "one"
        shell.rails = [rail]
        try show(Home(shell: shell))
        try await wait("Home takes focus on a channel") { self.focusFrame.map { abs($0.width - 380) < 4 } == true }
        try await moveFocus(right: 3)
        try await Task.sleep(for: .seconds(TVFeedRowChange.entryLimit + 0.5))
        let original = try XCTUnwrap(focusFrame)
        XCTAssertEqual(original.width, 380, accuracy: 4)

        shell.sections.insert(try section("one"), at: 0)
        try await Task.sleep(for: .seconds(1))
        let before = try XCTUnwrap(focusFrame)
        XCTAssertEqual(before.width, original.width, accuracy: 4)
        XCTAssertEqual(before.midX, original.midX, accuracy: 4)

        shell.sections.removeFirst()
        try await Task.sleep(for: .seconds(1))
        let after = try XCTUnwrap(focusFrame)
        XCTAssertEqual(after.width, before.width, accuracy: 4)
        XCTAssertEqual(after.midX, before.midX, accuracy: 4)
        XCTAssertEqual(after.midY, before.midY, accuracy: 4)
    }

    func testTheNextRowIsEnteredWhenTheFocusedTopRowGoes() async throws {
        shell.sections = try ["one", "two", "three"].map(section)
        shell.rails = [onNowRail()]
        try show(Home(shell: shell))
        try await wait("Home takes focus on a channel") { self.focusFrame.map { abs($0.width - 380) < 4 } == true }
        let first = try XCTUnwrap(focusFrame)
        // A page that has moved holds on to its top row.
        try await moveFocus(right: 1, inNextRow: true)
        try await moveFocusUp()
        try await moveFocus(right: 1)

        shell.rails = []
        try await wait("The next row takes focus") { self.focusFrame.map { $0.width < 300 } == true }
        try await Task.sleep(for: .milliseconds(500))
        let next = try XCTUnwrap(focusFrame)
        XCTAssertEqual(next.minX, first.minX, accuracy: 40, "On its first card")
        XCTAssertEqual(next.minY, first.minY, accuracy: 20, "At the top")
    }

    private struct HomeUnderMenu: View {
        let shell: Shell
        @FocusState private var menuHasFocus: Bool
        var body: some View {
            ZStack(alignment: .top) {
                TVSkylineSectionFeed(sections: shell.sections, tvRails: shell.rails, focusRequest: shell.focusRequest,
                                     isTopMenuFocused: shell.menuHasFocus, onTopMenuFocusRequest: {}, onItemTap: { _, _ in })
                Button("Menu") {}.focused($menuHasFocus).padding(.top, 30)
            }
            .onChange(of: menuHasFocus) { _, hasFocus in shell.menuHasFocus = hasFocus }
        }
    }

    func testRowsThatComeOrGoAboveThePageShowAtItsTopWhileTheMenuHasFocus() async throws {
        // Each row has its own number of cards, to tell which one is on top. A
        // Live TV row has one more than its channels.
        shell.sections = try [section("one", cards: 5), section("two", cards: 6), section("three", cards: 7)]
        try show(HomeUnderMenu(shell: shell))
        try await wait("Home takes focus") { self.focusFrame.map { $0.minY > 520 } == true }
        // A page that has moved holds on to its top row.
        try await moveFocus(right: 1, inNextRow: true)
        try await moveFocusUp()
        let top = try XCTUnwrap(focusFrame).minY
        try await moveFocus(to: XCTUnwrap(targets.min { $0.frame.minY < $1.frame.minY }))
        XCTAssertTrue(shell.menuHasFocus)

        func waitForTopRow(cards: Int, width: CGFloat, line: UInt = #line) async throws {
            try await wait("A row of \(cards) is on top", line: line) {
                self.targets.count { abs($0.frame.minY - top) < 20 && abs($0.frame.width - width) < 4 } == cards
            }
        }
        try await waitForTopRow(cards: 5, width: 176)
        shell.rails = [onNowRail("a", channels: 1)]
        try await waitForTopRow(cards: 2, width: 380)
        shell.rails = [onNowRail("b", channels: 2), onNowRail("a", channels: 1)]
        try await waitForTopRow(cards: 3, width: 380)
        shell.rails = [onNowRail("a", channels: 1)]
        try await waitForTopRow(cards: 2, width: 380)
        shell.rails = []
        try await waitForTopRow(cards: 5, width: 176)
        shell.sections.removeFirst()
        try await waitForTopRow(cards: 6, width: 176)
        XCTAssertTrue(shell.menuHasFocus, "Focus stays in the menu")
    }

    func testAnOutageLeavesTheOnNowRowAndItsFocusedCardOnHome() async throws {
        let monitor = ConnectionMonitor.shared
        let sections = try ["one", "two"].map(section)
        ResponseCache.shared.set(SectionsResponse(sections: sections), for: CacheKey.homeSections)
        defer {
            ResponseCache.shared.remove(CacheKey.homeSections)
            monitor.noteServerResponded()
        }
        shell.homeScope = LiveTVHomeScope(
            owner: HTTPRequestIdentity(serverId: "s", serverURL: "https://home.example", profileId: "p", clientFamily: "test"),
            generation: 1, revision: "1", supportsLive: true
        )
        var reads = 0
        var service = LiveTVService.live
        service.homeScope = { self.shell.homeScope }
        service.readSettings = { LiveTVSettings() }
        service.homeRows = { reads += 1; return [self.onNowRail().row] }
        service.onNowPage = { _ in
            LiveTVOnNowPage(items: self.onNowRail().items, page: .init(hasMore: false), position: nil,
                            lineupRevision: "1", serverTime: .now, timezone: "UTC")
        }
        try show(HomeView(homeFocusRequest: 1, tvService: service))
        try await wait("Home takes focus on a channel") { self.focusFrame.map { abs($0.width - 380) < 4 } == true }
        try await moveFocus(right: 2)
        let before = try XCTUnwrap(focusFrame)

        monitor.noteServerUnreachable()
        XCTAssertTrue(monitor.isOffline)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(focusFrame, before, "The same card")
        XCTAssertEqual(reads, 1, "Nothing is asked of a server that is out of reach")

        monitor.noteServerResponded()
        try await wait("The row is read again") { reads == 2 }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(focusFrame, before)

        // Another profile never sees them, with or without a server.
        monitor.noteServerUnreachable()
        shell.homeScope = nil
        try await wait("The row goes") { self.focusFrame.map { $0.width < 300 } == true }
        // Home is still moving focus to its new first card, which would take
        // focus from the page of the next test.
        try await waitUntilFocusRests()
    }

    func testARowThatArrivesAsHomeOpensIsEnteredFirst() async throws {
        shell.sections = try ["one", "two", "three"].map(section)
        try show(Home(shell: shell))
        try await wait("Home takes focus on its first poster") { self.focusFrame.map { $0.width < 200 } == true }
        let first = try XCTUnwrap(focusFrame)
        shell.rails = [onNowRail()]
        try await Task.sleep(for: .seconds(1))
        let new = try XCTUnwrap(focusFrame)
        XCTAssertEqual(new.width, 380, accuracy: 4, "A card of the new row, wider than a poster")
        XCTAssertEqual(new.minY, first.minY, accuracy: 20, "At the top")
    }

    func testWhatHappensToTheFocusedRowWhenRowsComeOrGo() {
        func change(_ old: [String], _ new: [String], focused: String?, menu: Bool = false, entered: Bool = false) -> TVFeedRowChange {
            TVFeedRowChange(from: old, to: new, focused: focused, menuHasFocus: menu, hasJustEntered: entered)
        }
        XCTAssertEqual(change(["a", "b"], ["tv", "a", "b"], focused: "a", entered: true), .enterAgain)
        XCTAssertEqual(change(["a", "b"], ["tv", "a", "b"], focused: "a"), .hold("a"))
        XCTAssertEqual(change(["a", "b"], ["tv", "a", "b"], focused: "b", entered: true), .hold("b"))
        XCTAssertEqual(change(["tv", "a", "b"], ["a", "b"], focused: "b"), .hold("b"))
        XCTAssertEqual(change(["a", "b"], ["tv", "a", "b"], focused: "a", menu: true, entered: true), .showTop)
        XCTAssertEqual(change(["a", "b"], ["a", "tv", "b"], focused: "a"), .none)
        XCTAssertEqual(change(["a", "b"], ["b"], focused: "a"), .enterAgain, "Focus went with its row")
        XCTAssertEqual(change(["a", "b"], ["b"], focused: "a", menu: true), .showTop)
        XCTAssertEqual(change(["a"], [], focused: "a"), .none)
        XCTAssertEqual(change(["a", "b"], ["a"], focused: "b"), .none, "The focus engine picks its neighbour")
        XCTAssertEqual(change([], ["a"], focused: nil), .none)
    }
}
#endif
