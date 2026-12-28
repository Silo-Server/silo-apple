import Foundation
import XCTest
@testable import Silo

/// A personal collection the way the server pages it: a cursor holds until
/// the collection's titles change, and is rejected from then on.
private final class CollectionServer: @unchecked Sendable {
    /// What the first page looks like from now on.
    enum FirstPage { case full, empty, short, last, inexactTotal }

    let handler = StubURLProtocol.Handler()
    private let lock = NSLock()
    private var ids: [String]
    private var revision = 1
    private var mark = ""
    private var firstPage = FirstPage.full
    private var failing: Set<Int> = []
    private var gates: [Int: StubURLProtocol.Gate] = [:]

    init(titles: Int) {
        ids = (0..<titles).map { "t\($0)" }
        handler.route(StubURLProtocol.path("/api/v2/catalog")) { [unowned self] in try await answer($0) }
    }

    func edit(_ change: (inout [String]) -> Void) {
        lock.withLock {
            change(&ids)
            revision += 1
        }
    }

    /// Titles from now on read "<id><mark>", to tell a fresh card from an old one.
    func setMark(_ mark: String) { lock.withLock { self.mark = mark } }

    func answerFirstPage(_ page: FirstPage) { lock.withLock { firstPage = page } }

    /// Drops the connection for pages starting at `offsets`.
    func fail(at offsets: Set<Int>) { lock.withLock { failing = offsets } }

    /// Holds the next page starting at `offset` until the gate opens.
    func hold(at offset: Int) -> StubURLProtocol.Gate {
        let gate = StubURLProtocol.Gate()
        lock.withLock { gates[offset] = gate }
        return gate
    }

    /// Where each requested page started, in order.
    var offsets: [Int] { handler.requests.map { Self.position($0).offset } }

    private static func position(_ request: StubURLProtocol.Request) -> (revision: Int?, offset: Int) {
        guard let parts = request.query["cursor"]?.split(separator: "-"), parts.count == 2 else { return (nil, 0) }
        return (Int(parts[0]), Int(parts[1]) ?? 0)
    }

    private func answer(_ request: StubURLProtocol.Request) async throws -> StubURLProtocol.Response {
        let (asked, offset) = Self.position(request)
        if let gate = lock.withLock({ gates.removeValue(forKey: offset) }) { await gate.wait() }
        return try lock.withLock {
            if failing.contains(offset) { throw URLError(.networkConnectionLost) }
            if let asked, asked != revision {
                return .json(#"{"type":"https://siloserver.org/docs/api/v2/problems/invalid_cursor","title":"Invalid cursor","status":400,"detail":"The catalog source changed. Restart from the first page."}"#,
                             status: 400, headers: ["Content-Type": "application/problem+json"])
            }
            let kind = offset == 0 ? firstPage : .full
            let limit = kind == .short ? 3 : Int(request.query["limit"] ?? "") ?? 0
            let end = min(offset + limit, ids.count)
            let cards = ids[offset..<(kind == .empty ? offset : end)]
                .map { #"{"content_id":"\#($0)","type":"\#($0.hasPrefix("ebook") ? "ebook" : "movie")","title":"\#($0 + mark)"}"# }
            let page = end < ids.count && kind != .last ? #""has_more":true,"next_cursor":"\#(revision)-\#(end)""# : #""has_more":false"#
            return .json(#"{"items":[\#(cards.joined(separator: ","))],"page":{\#(page)},"total":\#(ids.count),"total_exact":\#(kind != .inexactTotal),"window_cursor":"w"}"#)
        }
    }
}

/// Lets another profile be active for as long as one read takes.
private final class BriefProfileSwitch: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var once: String?
    private var active = "profile-one"

    /// The next look at the active profile finds `once`, every later one `then`.
    func answer(once: String, then: String) {
        lock.withLock { (self.once, active) = (once, then) }
    }

    override func string(forKey key: String) -> String? {
        guard key == SharedStorage.profileIdKey else { return super.string(forKey: key) }
        return lock.withLock {
            defer { once = nil }
            return once ?? active
        }
    }
}

@MainActor
final class CollectionDetailViewModelTests: XCTestCase {
    private let id = "paged-collection"
    private var artwork: ImageSizeCapability!

    override func setUp() async throws {
        let response = try APIv2FixtureTestSupport.decode(
            ImageSizeCapabilityResponse.self, named: "get_image_capabilities_ok", bundleClass: Self.self
        )
        artwork = ImageSizeCapability(platformPrefersLargeImages: true) { response }
        await artwork.refresh()
    }

    override func tearDown() {
        ResponseCache.shared.removeAll(withPrefix: CacheKey.catalogCollectionItems(id))
        super.tearDown()
    }

    private func client(
        _ handler: StubURLProtocol.Handler, defaults: UserDefaults? = nil,
        beforeOwnerRecheck: (@Sendable () async -> Void)? = nil
    ) async throws -> (SiloAPI, TokenStore) {
        let name = "CollectionDetailTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(defaults ?? UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                               defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "collection-test")
        await tokens.setServerUrl("https://collection.example")
        await tokens.setProfileId("profile-one")
        let http = HTTPClient(session: handler.makeSession(), tokenStore: tokens)
        return (SiloAPI(http: http, tokenStore: tokens, ownerRecheckBarrier: beforeOwnerRecheck,
                        imageSizeCapability: artwork), tokens)
    }

    /// A request is recorded before its answer reaches the gate, so wait for
    /// the gate itself before placing another at the same offset.
    private func waitUntilHeld(_ gate: StubURLProtocol.Gate,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while await gate.waiterCount == 0 {
            guard ContinuousClock.now < deadline else {
                return XCTFail("no request reached the gate", file: file, line: line)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func titles(_ range: Range<Int>, _ mark: String = "") -> [String] { range.map { "t\($0)\(mark)" } }

    /// A model showing the first `pages` pages.
    private func openedModel(_ server: CollectionServer, pages: Int) async throws -> (CollectionDetailViewModel, SiloAPI, TokenStore) {
        let (api, tokens) = try await client(server.handler)
        let model = CollectionDetailViewModel(api: api, tokens: tokens)
        await model.open(id)
        for _ in 1..<pages { await model.loadMore() }
        return (model, api, tokens)
    }

    func testFirstPageIsShownBeforeTheRestIsRead() async throws {
        let server = CollectionServer(titles: 130)
        let (model, _, _) = try await openedModel(server, pages: 1)

        XCTAssertEqual(server.offsets, [0], "nothing past the first page is read until the grid asks")
        XCTAssertEqual(model.items.count, 60)
        XCTAssertTrue(model.hasMore, "a partial list never passes for the whole collection")

        await model.loadMore()
        await model.loadMore()
        XCTAssertEqual(model.items.map(\.contentId), (0..<130).map { "t\($0)" })
        XCTAssertFalse(model.hasMore)
        await model.loadMore()
        XCTAssertEqual(server.offsets, [0, 60, 120])
        for request in server.handler.requests {
            XCTAssertEqual(request.query["source"], "user_collection")
            XCTAssertEqual(request.query["collection_id"], id)
            XCTAssertNil(request.query["sort"], "the collection keeps its own order")
            XCTAssertNil(request.query["offset"])
            let widths = artwork.requestQuery(for: .cards)
            XCTAssertFalse(widths.isEmpty)
            XCTAssertEqual(request.query.filter { widths.keys.contains($0.key) }, widths)
        }
    }

    func testCollectionPastOneHundredPagesLoadsToItsEnd() async throws {
        let server = CollectionServer(titles: 6_060)
        let (model, _, _) = try await openedModel(server, pages: 101)
        XCTAssertEqual(model.items.count, 6_060)
        XCTAssertFalse(model.hasMore)
    }

    func testFailedPageKeepsTheCardsAndCanBeAskedForAgain() async throws {
        let server = CollectionServer(titles: 130)
        let (model, _, _) = try await openedModel(server, pages: 2)
        XCTAssertFalse(model.nextPageFailed)
        server.fail(at: [120])
        await model.loadMore()
        XCTAssertTrue(model.nextPageFailed, "the page offers Retry")
        XCTAssertEqual(model.items.count, 120)
        XCTAssertTrue(model.hasMore)
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.error)

        server.fail(at: [])
        await model.loadMore()
        XCTAssertFalse(model.nextPageFailed)
        XCTAssertEqual(model.items.count, 130)
        XCTAssertEqual(server.offsets, [0, 60, 120, 120], "the loaded pages are not read again")
    }

    /// The server can answer with an empty page and a cursor when it skipped
    /// titles the profile may not see.
    func testEmptyFirstPageIsNotAnEmptyCollection() async throws {
        let handler = StubURLProtocol.Handler()
        let empty = #"{"items":[],"page":{"has_more":true,"next_cursor":"next"},"total":1,"total_exact":true,"window_cursor":"w"}"#
        let last = #"{"items":[{"content_id":"seen","type":"movie","title":"Seen"}],"page":{"has_more":false},"total":1,"total_exact":true,"window_cursor":"w"}"#
        handler.expect({ $0.query["cursor"] != nil }) { _ in throw URLError(.networkConnectionLost) }
        handler.route({ $0.query["cursor"] != nil }) { _ in .json(last) }
        handler.route(StubURLProtocol.any) { _ in .json(empty) }
        let (api, tokens) = try await client(handler)
        let model = CollectionDetailViewModel(api: api, tokens: tokens)

        await model.open(id)
        XCTAssertNotNil(model.error, "the page shows a retry, not an empty collection")
        await model.refresh(id)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.items.map(\.contentId), ["seen"])
    }

    func testEditBetweenPagesKeepsTheLoadedCardsUntilTheyAreReadAgain() async throws {
        let server = CollectionServer(titles: 300)
        let (model, _, _) = try await openedModel(server, pages: 2)
        server.edit { $0.removeAll { $0 == "t3" } }
        let gate = server.hold(at: 60)
        let more = Task { await model.loadMore() }
        defer { more.cancel() }
        // The rejected cursor, the new first page, then the held second page.
        try await server.handler.waitForRequest { $0.query["cursor"] == "2-60" }
        XCTAssertEqual(model.items.count, 120, "no card goes while the list is read again")
        await gate.open()
        await more.value

        XCTAssertGreaterThan(model.items.count, 120)
        XCTAssertEqual(model.items.map(\.contentId),
                       (0..<300).map { "t\($0)" }.filter { $0 != "t3" }.prefix(model.items.count).map { $0 })
        XCTAssertTrue(model.hasMore)
    }

    func testReturnFromATitleKeepsTheLaterPages() async throws {
        let server = CollectionServer(titles: 300)
        let (model, _, _) = try await openedModel(server, pages: 3)
        server.setMark(" new")
        await model.open(id)
        XCTAssertEqual(server.offsets, [0, 60, 120, 0], "one page is read, however far the grid was scrolled")
        XCTAssertEqual(model.items.map(\.contentId), (0..<180).map { "t\($0)" })
        XCTAssertEqual(model.items.first?.title, "t0 new")
        await model.loadMore()
        XCTAssertEqual(model.items.count, 240)
    }

    /// The page names how many titles the collection has. The server's number
    /// counts ebooks, which the app leaves out, so it can't be that one. It
    /// still tells whether the collection changed.
    func testEbooksAreNotCountedAndDoNotMakeAReturnReadEveryPage() async throws {
        let server = CollectionServer(titles: 130)
        server.edit { $0[70] = "ebook" }
        let (model, _, _) = try await openedModel(server, pages: 2)
        XCTAssertNil(model.total)

        await model.open(id)
        XCTAssertEqual(server.offsets, [0, 60, 0])
        XCTAssertEqual(model.items.count, 119)

        await model.loadMore()
        XCTAssertEqual(model.items.count, 129)
        XCTAssertFalse(model.hasMore)
        XCTAssertNil(model.total)
    }

    func testAWholeCollectionIsCountedWithoutItsEbooks() async throws {
        let server = CollectionServer(titles: 5)
        server.edit { $0[2] = "ebook" }
        let (model, _, _) = try await openedModel(server, pages: 1)
        XCTAssertEqual(model.total, 4)
    }

    func testReturnAfterAChangeReadsEveryLoadedPageAgain() async throws {
        // Watching a title drops the cached collection pages. An edit made on
        // another device shows in the collection's size.
        let changes: [(String, @MainActor (CollectionServer) -> Void)] = [
            ("a title was watched here", { _ in ResponseCache.shared.removeAll(withPrefix: "collection:") }),
            ("a title was added elsewhere", { server in server.edit { $0.append("added") } }),
        ]
        for (name, change) in changes {
            let server = CollectionServer(titles: 300)
            let (model, _, _) = try await openedModel(server, pages: 2)
            server.setMark(" new")
            change(server)

            // Cut off halfway, the old cards stay and still count as old.
            server.fail(at: [60])
            await model.open(id)
            XCTAssertEqual(model.items.map(\.title), titles(0..<120), name)
            XCTAssertFalse(model.nextPageFailed, "\(name): nothing asked for another page")

            server.fail(at: [])
            await model.open(id)
            XCTAssertEqual(model.items.map(\.title), titles(0..<180, " new"), name)
            XCTAssertEqual(server.offsets, [0, 60, 0, 60, 0, 60, 120], name)
            ResponseCache.shared.removeAll(withPrefix: CacheKey.catalogCollectionItems(id))
        }
    }

    /// The first page alone can't tell whether later cards still stand when
    /// it is empty, shorter than before or the last one, or when the server
    /// only estimates the size.
    func testReturnReadsEveryPageAgainWhenTheFirstOneProvesNothing() async throws {
        let answers: [(CollectionServer.FirstPage, Range<Int>, hasMore: Bool)] = [
            (.empty, 60..<240, true), (.short, 0..<183, true),
            (.last, 0..<60, false), (.inexactTotal, 0..<180, true),
        ]
        for (firstPage, expected, hasMore) in answers {
            let server = CollectionServer(titles: 300)
            let (model, _, _) = try await openedModel(server, pages: 2)
            server.setMark(" new")
            server.answerFirstPage(firstPage)
            await model.open(id)
            XCTAssertEqual(model.items.map(\.title), titles(expected, " new"), "\(firstPage)")
            XCTAssertEqual(model.hasMore, hasMore, "\(firstPage)")
            ResponseCache.shared.removeAll(withPrefix: CacheKey.catalogCollectionItems(id))
        }
    }

    /// The last card on screen has appeared already, so the grid asks for
    /// nothing until new cards follow it.
    func testRefreshOfAWholeCollectionShowsTitlesAddedToItsEnd() async throws {
        let server = CollectionServer(titles: 120)
        let (model, _, _) = try await openedModel(server, pages: 2)
        XCTAssertFalse(model.hasMore)
        server.edit { $0 += (120..<300).map { "t\($0)" } }
        await model.refresh(id)
        XCTAssertGreaterThanOrEqual(model.items.count, 120 + catalogGridLoadMoreLead)
        XCTAssertTrue(model.hasMore)
    }

    func testShortFirstPageStaysWhenTheNextOneFails() async throws {
        let server = CollectionServer(titles: 130)
        server.answerFirstPage(.short)
        server.fail(at: [3])
        let (model, _, _) = try await openedModel(server, pages: 1)
        XCTAssertEqual(model.items.map(\.title), titles(0..<3))
        XCTAssertNil(model.error)
        XCTAssertTrue(model.nextPageFailed)
    }

    func testCachedFirstPageOffersRetryWithoutAConnection() async throws {
        let server = CollectionServer(titles: 130)
        server.edit { $0.insert("t0", at: 1) }
        let (_, api, tokens) = try await openedModel(server, pages: 1)
        server.fail(at: [0])
        let reopened = CollectionDetailViewModel(api: api, tokens: tokens)
        await reopened.open(id)
        XCTAssertEqual(reopened.items.map(\.title), titles(0..<59), "a title listed twice shows once")

        await reopened.loadMore()
        XCTAssertTrue(reopened.nextPageFailed)
        server.fail(at: [])
        await reopened.loadMore()
        XCTAssertFalse(reopened.nextPageFailed)
        XCTAssertEqual(reopened.items.map(\.title), titles(0..<119))
    }

    /// A title marked watched while a page is on its way can be missing from
    /// that page's answer.
    func testChangeHereDuringAReadReadsThePageOnceMore() async throws {
        for changesAgain in [false, true] {
            let server = CollectionServer(titles: 130)
            let (model, _, _) = try await openedModel(server, pages: 1)
            let first = server.hold(at: 60)
            let more = Task { await model.loadMore() }
            defer { more.cancel() }
            try await waitUntilHeld(first)
            let second = server.hold(at: 60)
            ResponseCache.shared.removeAll(withPrefix: "collection:")
            await first.open()
            try await waitUntilHeld(second)
            XCTAssertEqual(model.items.count, 60, "the outdated page is not shown")
            if changesAgain { ResponseCache.shared.removeAll(withPrefix: "collection:") }
            await second.open()
            await more.value

            XCTAssertEqual(server.offsets, [0, 60, 60])
            XCTAssertEqual(model.items.count, changesAgain ? 60 : 120)
            XCTAssertEqual(model.nextPageFailed, changesAgain)
        }
    }

    func testFirstOpenIsNeverEmptyBecauseOfChangesHere() async throws {
        let server = CollectionServer(titles: 130)
        let (api, tokens) = try await client(server.handler)
        let model = CollectionDetailViewModel(api: api, tokens: tokens)
        var gate = server.hold(at: 0)
        let opening = Task { await model.open(id) }
        defer { opening.cancel() }
        for request in 1...2 {
            try await waitUntilHeld(gate)
            XCTAssertTrue(model.isLoading, "the empty state waits for the answer")
            ResponseCache.shared.removeAll(withPrefix: "collection:")
            let held = gate
            if request == 1 { gate = server.hold(at: 0) }
            await held.open()
        }
        await opening.value
        XCTAssertEqual(model.items.map(\.title), titles(0..<60))

        server.setMark(" new")
        await model.open(id)
        XCTAssertEqual(model.items.first?.title, "t0 new", "the next visit reads them again")
    }

    /// The grid asks once per card, so an ask it makes over cached cards must
    /// outlast the refresh running at that moment.
    func testNextPageAskedForDuringARefreshFollowsIt() async throws {
        let server = CollectionServer(titles: 130)
        let (_, api, tokens) = try await openedModel(server, pages: 2)
        let gate = server.hold(at: 0)
        let reopened = CollectionDetailViewModel(api: api, tokens: tokens)
        let opening = Task { await reopened.open(id) }
        defer { opening.cancel() }
        try await waitUntilHeld(gate)
        XCTAssertEqual(reopened.items.count, 60, "the cached first page shows at once")
        XCTAssertTrue(reopened.hasMore)

        await reopened.loadMore()
        XCTAssertEqual(reopened.items.count, 60)
        await gate.open()
        await opening.value
        XCTAssertEqual(reopened.items.count, 120)
    }

    func testProfileSwitchDuringAPageDropsThePreviousProfilesCards() async throws {
        let server = CollectionServer(titles: 130)
        let (model, _, tokens) = try await openedModel(server, pages: 1)
        let gate = server.hold(at: 60)
        let more = Task { await model.loadMore() }
        defer { more.cancel() }
        try await server.handler.waitForRequest { $0.query["cursor"] != nil }
        await tokens.setProfileId("profile-two")
        await gate.open()
        await more.value
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertNotNil(model.error)

        await model.refresh(id)
        XCTAssertEqual(model.items.count, 60)
        XCTAssertEqual(server.handler.requests.last?.header("x-profile-id"), "profile-two")
    }

    /// The model and the request each note the active profile. A switch
    /// between the two that is undone in time must not show the other's cards.
    func testCardsReadForAnotherProfileAreDropped() async throws {
        let name = "CollectionDetailTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(BriefProfileSwitch(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let server = CollectionServer(titles: 130)
        let (api, tokens) = try await client(server.handler, defaults: defaults) {
            defaults.answer(once: "profile-two", then: "profile-one")
        }
        let model = CollectionDetailViewModel(api: api, tokens: tokens)
        defaults.answer(once: "profile-one", then: "profile-two")
        await model.open(id)
        XCTAssertEqual(server.handler.requests.map { $0.header("x-profile-id") }, ["profile-two"])
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertNotNil(model.error)
    }
}
