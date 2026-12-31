#if os(iOS)
import XCTest
@testable import Silo

/// Lineups of thousands open where the viewer is.
@MainActor
final class LiveTVPlaceTests: XCTestCase {
    private let channels = (0..<400).map { LiveTVChannel(id: "c\($0)", name: "Station \($0)") }
    private var requests: [[String: String]] = []

    /// Answers as the server does: `around` puts the channel near the middle
    /// of the page, and an unknown one is not found.
    private func page(_ listing: LiveTVListing?, cursor: String?, limit: Int, in list: [LiveTVChannel]) throws -> (Int, ArraySlice<LiveTVChannel>) {
        var query: [String: String] = [:]
        query["cursor"] = cursor
        listing?.apply(to: &query)
        requests.append(query)
        var start = Int(query["cursor"] ?? query["offset"] ?? "") ?? 0
        if let id = query["around"] {
            guard let index = list.firstIndex(where: { $0.id == id }) else { throw LiveTVFixtures.notFound }
            start = max(0, index - limit / 2)
        }
        return (start, list.dropFirst(start).prefix(limit))
    }

    private func store() -> LiveTVStore {
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.firstPage = { LiveTVChannelList(items: Array(self.channels.prefix(40)), page: .init(hasMore: true), lineupRevision: "1") }
        service.channels = { XCTFail("The phone never needs the whole lineup"); throw CancellationError() }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "1") }
        service.onNowPage = { query in
            if let id = query.channelId {
                return LiveTVOnNowPage(items: [LiveTVOnNowItem(channel: LiveTVChannel(id: id, name: id))],
                                       lineupRevision: "1", serverTime: .now, timezone: "UTC")
            }
            let list = query.favoritesOnly ? Array(self.channels.prefix(3)) : self.channels
            let (start, items) = try self.page(query.listing, cursor: query.cursor, limit: query.limit, in: list)
            let end = start + items.count
            return LiveTVOnNowPage(items: items.map { LiveTVOnNowItem(channel: $0) },
                                   page: .init(hasMore: end < list.count, nextCursor: String(end)), position: .init(offset: start),
                                   lineupRevision: "1", serverTime: .now, timezone: "UTC")
        }
        service.guidePage = { query in
            let (start, items) = try self.page(query.listing, cursor: query.cursor, limit: query.limit, in: self.channels)
            let end = start + items.count
            return LiveTVGuidePage(items: items.map { LiveTVGuideRow(channel: $0, cells: []) },
                                   page: .init(hasMore: end < self.channels.count, nextCursor: String(end)), lineupRevision: "1",
                                   start: query.start, end: query.end, serverTime: .now, timezone: "UTC", position: .init(offset: start))
        }
        return LiveTVStore(service: service)
    }

    private func wait(_ ready: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(ready(), line: line)
    }

    // Search for a channel, play it, cancel the search.
    func testListsOpenAroundTheChannelFoundBySearch() async throws {
        let store = store()
        defer { store.reset() }
        store.search("Station 300")
        store.watchChannel("c300")
        store.showOnNow()
        try await wait { store.onNowLoad == .loaded }
        store.search("")
        try await wait { store.onNow?.item(for: "c300") != nil }
        XCTAssertEqual(store.onNow?.items.count, 40)

        store.requestFullGuide(channelID: "c300")
        store.showGuide()
        try await wait { store.guide?.row(for: "c300") != nil }
        XCTAssertEqual(store.guide?.rows.count, 40, "Not the 300 rows before it")
        XCTAssertEqual(store.returnChannelID, "c300")
    }

    func testAListOpenedFarDownGrowsBothWaysAndKeepsItsRowsOnARefresh() async throws {
        let store = store()
        defer { store.reset() }
        store.watchChannel("c300")
        store.showOnNow()
        try await wait { store.onNow?.startOffset == 280 }
        store.loadMore(.onNow, earlier: true)
        try await wait { store.onNow?.startOffset == 240 && store.loadingMore.isEmpty }
        store.loadMore(.onNow)
        try await wait { store.onNow?.items.count == 120 && store.loadingMore.isEmpty }
        let ids = (240..<360).map { "c\($0)" }
        XCTAssertEqual(store.onNow?.items.map(\.id), ids)
        requests = []
        store.showOnNow()
        try await wait { store.onNowLoad == .loaded && !self.requests.isEmpty }
        try await wait { store.onNow?.items.map(\.id) == ids }
    }

    // The channel playing changed since the guide opened: found by search, or on On Now.
    func testARefreshOfTheGuideKeepsItsRowsAndOnlyOpeningItGoesToTheChannel() async throws {
        let store = store()
        defer { store.reset() }
        store.showGuide()
        try await wait { store.guideLoad == .loaded }
        store.watchChannel("c300")
        requests = []
        store.reloadGuide()
        try await wait { !self.requests.isEmpty && store.guideLoad == .loaded }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(store.guide?.startOffset, 0)
        XCTAssertNil(requests.first?["around"])

        store.requestFullGuide(channelID: "c300")
        try await wait { store.guide?.row(for: "c300") != nil }
        XCTAssertEqual(store.guide?.startOffset, 280)
    }

    /// The guide was opened on the channel playing, whose rows begin far down.
    func testGuideStartsOverAtTheFirstChannelAndAtNow() async throws {
        let store = store()
        defer { store.reset() }
        store.watchChannel("c300")
        store.requestFullGuide(channelID: "c300")
        try await wait { store.guideLoad == .loaded && store.guide?.startOffset == 280 }
        store.shiftWindow(by: LiveTVGuideLoader.shift)
        try await wait { store.guideLoad == .loaded && !store.followsNow }
        // Rows on their way for the old place must not land in the new one.
        store.loadMore(.fullGuide, earlier: true)
        store.resetGuide()
        try await wait { store.guideLoad == .loaded && store.guide != nil }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(store.guide?.rows.first?.id, "c0")
        XCTAssertEqual(store.guide?.startOffset, 0)
        XCTAssertTrue(store.followsNow)
        XCTAssertEqual(store.guide?.start, store.windowStart)
        XCTAssertNil(store.returnChannelID)
        XCTAssertTrue(store.loadingMore.isEmpty)

        // At the top already, there is nothing to read again.
        requests = []
        store.resetGuide()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(requests.isEmpty)
    }

    func testOnNowStartsOverAtTheFirstChannelWhateverPlays() async throws {
        let store = store()
        defer { store.reset() }
        store.watchChannel("c300")
        store.showOnNow()
        try await wait { store.onNowLoad == .loaded && store.onNow?.startOffset == 280 }
        store.loadMore(.onNow, earlier: true)
        store.resetOnNow()
        try await wait { store.onNowLoad == .loaded && store.onNow?.startOffset == 0 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(store.onNow?.items.map(\.id), (0..<40).map { "c\($0)" })
        XCTAssertTrue(store.loadingMore.isEmpty)
        // The rows after them can still be read, and are not read again from the top.
        store.loadMore(.onNow)
        try await wait { store.onNow?.items.count == 80 && store.loadingMore.isEmpty }
        requests = []
        store.resetOnNow()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(requests.isEmpty)

        // Coming from the guide, the list does not open on the channel playing.
        store.showGuide()
        try await wait { store.guideLoad == .loaded }
        store.resetOnNow()
        store.showOnNow()
        try await wait { !self.requests.isEmpty && store.onNowLoad == .loaded }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.onNow?.startOffset, 0)
    }

    // Rows that arrive during a scroll or its bounce cannot be kept from jumping.
    func testRowsAboveWaitUntilTheListRests() async throws {
        let store = store()
        defer { store.reset() }
        store.watchChannel("c300")
        store.showOnNow()
        try await wait { store.onNow?.startOffset == 280 }
        let (list, other) = (NSObject(), NSObject())
        store.rowsMove(true, in: list)
        requests = []
        store.loadMore(.onNow, earlier: true)
        try await wait { !self.requests.isEmpty }
        store.rowsMove(false, in: other)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.onNow?.startOffset, 280)
        store.rowsMove(false, in: list)
        try await wait { store.onNow?.startOffset == 240 }
    }

    func testAChannelOutsideTheFilterLeavesTheListAtItsStart() async throws {
        let store = store()
        defer { store.reset() }
        store.watchChannel("c300")
        store.showOnNow()
        try await wait { store.onNowLoad == .loaded }
        store.setFilter(.favorites)
        try await wait { store.onNow?.items.map(\.id) == ["c0", "c1", "c2"] }
        XCTAssertEqual(store.onNow?.startOffset, 0)
    }
}
#endif
