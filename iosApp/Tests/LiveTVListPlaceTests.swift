#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

/// The channel lists on screen, far down a lineup of thousands. Nothing but the
/// viewer and an opening list may move the rows.
@MainActor
final class LiveTVListPlaceTests: XCTestCase {
    private let lineup = (0..<4000).map { index -> LiveTVChannel in
        // Rows that look alike would hide a jump.
        var channel = LiveTVChannel(id: "c\(index)", name: String(repeating: "█", count: 1 + index * 7 % 17))
        channel.number = String(index)
        channel.mode = "live"
        return channel
    }
    private var channels: [LiveTVChannel] = []
    private var revision = "1"
    private var reads = 0
    private var window: UIWindow?

    override func setUp() async throws { channels = lineup }
    override func tearDown() async throws { window?.isHidden = true }

    private func makeStore() -> LiveTVStore {
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.firstPage = {
            LiveTVChannelList(items: Array(self.channels.prefix(40)), page: .init(hasMore: true), lineupRevision: self.revision)
        }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: self.revision) }
        service.observeEvents = { _ in }
        service.onNowPage = { query in
            if let id = query.channelId {
                return LiveTVOnNowPage(items: [LiveTVOnNowItem(channel: LiveTVChannel(id: id, name: id))],
                                       lineupRevision: self.revision, serverTime: .now, timezone: "UTC")
            }
            self.reads += 1
            var asked: [String: String] = [:]
            asked["cursor"] = query.cursor
            query.listing?.apply(to: &asked)
            var start = Int(asked["cursor"] ?? asked["offset"] ?? "") ?? 0
            if let id = asked["around"], let index = self.channels.firstIndex(where: { $0.id == id }) {
                start = max(0, index - query.limit / 2)
            }
            let items = self.channels.dropFirst(start).prefix(query.limit)
            let end = start + items.count
            return LiveTVOnNowPage(items: items.map { LiveTVOnNowItem(channel: $0) },
                                   page: .init(hasMore: end < self.channels.count, nextCursor: String(end)), position: .init(offset: start),
                                   lineupRevision: self.revision, serverTime: .now, timezone: "UTC")
        }
        return LiveTVStore(service: service)
    }

    @Observable final class Room {
        var width: CGFloat = .infinity
        var height: CGFloat = .infinity
    }
    private let room = Room()

    private struct OnNow: View {
        let store: LiveTVStore
        let room: Room
        var body: some View {
            LiveTVOnNowView(store: store, items: store.onNow?.items ?? [], onDetails: { _, _ in }, onWatch: { _ in })
                .frame(maxWidth: room.width, maxHeight: room.height)
        }
    }

    /// The lists as the app shows them, on the channel playing.
    private func open(_ list: String, playing index: Int, width: CGFloat? = nil) async throws -> (LiveTVStore, UIScrollView) {
        let store = makeStore()
        store.stream.tune(lineup[index], store: store)
        store.stream.expanded = false
        store.watchChannel(lineup[index].id)
        store.showOnNow()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let browser = LiveTVChannelBrowser(store: store, channelID: lineup[index].id, select: { _ in })
        let view = list == "on now" ? AnyView(OnNow(store: store, room: room)) : AnyView(browser)
        window.rootViewController = UIHostingController(rootView: view.frame(maxWidth: width ?? .infinity))
        window.windowLevel = .alert + 1
        window.makeKeyAndVisible()
        self.window = window
        try await wait { store.onNowLoad == .loaded && self.scrollView(in: window) != nil }
        try await Task.sleep(for: .milliseconds(700))
        let scroll = try XCTUnwrap(scrollView(in: window))
        scroll.showsVerticalScrollIndicator = false
        return (store, scroll)
    }

    /// As a finger does it. Only that takes the list off the row it opened on.
    private func drag(_ scroll: UIScrollView, to y: CGFloat) {
        scroll.delegate?.scrollViewWillBeginDragging?(scroll)
        scroll.setContentOffset(CGPoint(x: 0, y: y), animated: false)
        scroll.delegate?.scrollViewDidEndDragging?(scroll, willDecelerate: false)
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, scroll.contentSize.height > 1000 { return scroll }
        return view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    private func wait(_ ready: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready(), line: line)
    }

    /// The lower half of the screen as it is drawn, one line for each point.
    private func picture() throws -> [[UInt8]] {
        let bounds = try XCTUnwrap(window).bounds
        return try picture(width: 60, height: Int(bounds.height / 2) - 60, from: bounds.midY)
    }

    /// Only that card has a bright line around its picture.
    private func showsThePlayingCard() throws -> Bool {
        let bounds = try XCTUnwrap(window).bounds
        let edges = try picture(width: Int(bounds.width), height: Int(bounds.height), from: 0).map { line in
            line.split { $0 < 225 }.contains { $0.count > 100 }
        }
        return zip(edges, edges.dropFirst()).filter { !$0 && $1 }.count == 2
    }

    private func picture(width: Int, height: Int, from top: CGFloat) throws -> [[UInt8]] {
        let window = try XCTUnwrap(window)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            context.cgContext.scaleBy(x: CGFloat(width) / window.bounds.width, y: 1)
            context.cgContext.translateBy(x: 0, y: -top)
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        var pixels = [UInt8](repeating: 0, count: width * height)
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
        context?.draw(try XCTUnwrap(image.cgImage), in: CGRect(x: 0, y: 0, width: width, height: height))
        return (0..<height).map { Array(pixels[$0 * width..<($0 + 1) * width]) }
    }

    /// How many points the rows moved, or nil when these are other rows.
    private func movement(_ before: [[UInt8]], _ after: [[UInt8]]) -> Int? {
        let shifts = (-80...80).map { shift -> (shift: Int, difference: Double) in
            let lines = before.indices.filter { after.indices.contains($0 + shift) }
            let sum = lines.reduce(0) { sum, line in
                sum + zip(before[line], after[line + shift]).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            }
            return (shift, Double(sum) / Double(lines.count * before[0].count))
        }
        let best = shifts.min { ($0.difference, abs($0.shift)) < ($1.difference, abs($1.shift)) }!
        return best.difference < 1.5 ? best.shift : nil
    }

    func testAListOpenedFarDownStaysThere() async throws {
        for list in ["on now", "player"] {
            let (store, scroll) = try await open(list, playing: 1738)
            defer { store.reset() }
            let (offset, before) = (scroll.contentOffset.y, reads)
            XCTAssertGreaterThan(offset, 100, "\(list) opens on the channel playing")
            try await Task.sleep(for: .seconds(2))
            XCTAssertEqual(scroll.contentOffset.y, offset, accuracy: 1, list)
            XCTAssertEqual(reads, before, "\(list) reads nothing nobody asked for")
            XCTAssertEqual(store.onNow?.startOffset, 1718, list)
        }
    }

    func testEarlierRowsArriveWithoutMovingTheOnesOnScreen() async throws {
        // One, two and, on an iPad, three columns: a page of 40 does not fill those evenly.
        for (list, width) in [("on now", 190.0), ("on now", 402.0), ("on now", 760.0), ("player", 402.0)] {
            let (store, scroll) = try await open(list, playing: 1738, width: width)
            defer { store.reset() }
            for start in [1678, 1638] {
                drag(scroll, to: 30 - scroll.adjustedContentInset.top)
                try await Task.sleep(for: .milliseconds(150))
                let before = try picture()
                XCTAssertNotEqual(store.onNow?.startOffset, start, "Taken before the rows arrived")
                try await wait { store.onNow?.startOffset == start }
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertEqual(movement(before, try picture()), 0, "\(list), \(width) wide")
                XCTAssertEqual(store.onNow?.startOffset, start, "One page for one visit to the top")
            }
        }
    }

    // An iPad that is turned, or its window made wider or narrower.
    func testTheChannelPlayingStaysOnScreenWhenTheColumnsChange() async throws {
        room.width = 402
        let (store, _) = try await open("on now", playing: 1738)
        defer { store.reset() }
        XCTAssertTrue(try showsThePlayingCard())
        for width in [190.0, 402, 760, 402, 190, 760] {
            // A turn first makes the list lower, and then the sidebar comes or goes.
            for (between, height) in [(room.width, 300.0), (260, 300), (width, .infinity)] {
                (room.width, room.height) = (between, height)
                try await Task.sleep(for: .milliseconds(30))
            }
            try await Task.sleep(for: .milliseconds(800))
            XCTAssertTrue(try showsThePlayingCard(), "\(width) wide")
        }
    }

    func testARefreshNeverMovesTheRows() async throws {
        for list in ["on now", "player"] {
            channels = lineup
            let (store, scroll) = try await open(list, playing: 1738)
            defer { store.reset() }
            await store.loadLineup()
            drag(scroll, to: scroll.contentOffset.y + 700)
            try await Task.sleep(for: .milliseconds(300))
            let before = try picture()
            // The channel playing is one these rows do not hold, and the lineup lost
            // channels before them: whole rows, for any number of columns here.
            store.watchChannel("c3000")
            channels.removeFirst(12)
            revision += "1"
            let asked = reads
            store.note(lineupRevision: revision)
            try await wait { self.reads > asked && store.onNowLoad == .loaded }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(movement(before, try picture()), 0, list)
        }
    }
}
#endif
