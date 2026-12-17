import Foundation
import XCTest
@testable import Silo

/// Settings' Not interested list: the `/api/v2/not-interested` pages and
/// capability, and the list model's paging, clearing and sync rules.
final class NotInterestedListAPITests: XCTestCase {
    /// With `profileChangesAfterAnswer`, the profile switches once a read's
    /// answer has arrived, before the read hands it back.
    private func client(stub: APIv2TestStub, profileChangesAfterAnswer: Bool = false) async throws -> SiloAPI {
        let name = "NotInterestedListAPITests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "not-interested-test")
        await tokens.setServerUrl("https://marks.example")
        await tokens.setProfileId("profile-one")
        let http = HTTPClient(session: stub.makeSession(), tokenStore: tokens)
        guard profileChangesAfterAnswer else { return SiloAPI(http: http, tokenStore: tokens) }
        return SiloAPI(http: http, tokenStore: tokens, ownerRecheckBarrier: {
            await tokens.setProfileId("profile-two")
        })
    }

    private func page(_ ids: [String], next: String?, hasMore: Bool? = nil) -> String {
        let items = ids.map { #"{"content_id":"\#($0)","type":"movie","title":"\#($0)","year":1995}"# }
            .joined(separator: ",")
        let more = hasMore ?? (next != nil)
        let cursor = next.map { #","next_cursor":"\#($0)""# } ?? ""
        return #"{"items":[\#(items)],"page":{"has_more":\#(more)\#(cursor)}}"#
    }

    func testReadsOnePageAtATimeAsTheProfile() async throws {
        let stub = APIv2TestStub()
        let api = try await client(stub: stub)
        stub.sequence([.json(200, page(["movie:heat", "series:lost"], next: "c2")),
                       .json(200, page(["movie:last"], next: nil))])

        let first = try await api.notInterestedPage(cursor: nil)
        let second = try await api.notInterestedPage(cursor: "c2")

        XCTAssertEqual(first.items.map(\.contentId), ["movie:heat", "series:lost"])
        XCTAssertEqual(first.items.first?.year, 1995)
        XCTAssertEqual(first.nextCursor, "c2")
        XCTAssertEqual(second.items.map(\.contentId), ["movie:last"])
        XCTAssertNil(second.nextCursor)
        let requests = stub.requests
        XCTAssertEqual(requests.map(\.path), ["/api/v2/not-interested", "/api/v2/not-interested"])
        XCTAssertEqual(requests.map { $0.query["cursor"] }, [nil, "c2"])
        for request in requests {
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.query["limit"], "50")
            XCTAssertEqual(request.header("x-profile-id"), "profile-one")
        }
    }

    @MainActor
    func testRejectedCursorRestartsOnRetryEvenAfterAFailedRestart() async throws {
        let stub = APIv2TestStub()
        let api = try await client(stub: stub)
        stub.sequence([
            .json(200, page(["movie:old"], next: "expired")),
            .json(400, #"{"type":"https://siloserver.org/docs/api/v2/problems/invalid_cursor","title":"Invalid cursor","status":400,"detail":"Restart from the first page."}"#),
            .failure(URLError(.networkConnectionLost)),
            .json(200, page(["movie:new"], next: "fresh")),
            .json(200, page(["movie:next"], next: nil)),
        ])
        let model = NotInterestedListModel(dependencies: .init(
            page: { try await api.notInterestedPage(cursor: $0) }, clear: { _, _ in .skipped }
        ))
        await model.loadIfNeeded()
        await model.loadMore()
        XCTAssertTrue(model.loadMoreFailed)
        XCTAssertNil(model.nextCursor)
        await model.loadMore()
        XCTAssertTrue(model.loadMoreFailed)
        XCTAssertTrue(model.hasMore)
        XCTAssertEqual(model.items.map(\.contentId), ["movie:old"])
        await model.loadMore()
        XCTAssertEqual(stub.requests.map { $0.query["cursor"] }, [nil, "expired", nil, nil, "fresh"])
        XCTAssertEqual(model.items.map(\.contentId), ["movie:new", "movie:next"])
        XCTAssertFalse(model.hasMore)
        XCTAssertFalse(model.loadMoreFailed)
    }

    func testMorePagesWithoutACursorFail() async throws {
        let stub = APIv2TestStub()
        let api = try await client(stub: stub)
        stub.sequence([.json(200, page(["movie:one"], next: nil, hasMore: true))])

        do {
            _ = try await api.notInterestedPage(cursor: nil)
            XCTFail("a list that says there is more must say where it continues")
        } catch APIv2Error.invalidPersonalListContinuation {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testCapabilityGatesTheList() async throws {
        let stub = APIv2TestStub()
        let api = try await client(stub: stub)
        stub.sequence([
            .json(200, #"{"revision":"r1","state":"available"}"#),
            .json(200, #"{"revision":"r1","state":"unsupported"}"#),
            .json(404, #"{"type":"about:blank","status":404}"#),
            .json(404, #"{"type":"https://silo.example/problems/not_found","title":"Not Found","status":404,"detail":"No such route."}"#),
            .failure(URLError(.networkConnectionLost)),
            .json(503, #"{"type":"about:blank","status":503}"#),
        ])

        let available = await api.notInterestedListSupported()
        let unsupported = await api.notInterestedListSupported()
        let olderServer = await api.notInterestedListSupported()
        let olderV2Server = await api.notInterestedListSupported()
        let dropped = await api.notInterestedListSupported()
        let unavailable = await api.notInterestedListSupported()

        XCTAssertEqual(available, true)
        XCTAssertEqual(unsupported, false)
        XCTAssertEqual(olderServer, false, "a server that predates the route has no list")
        XCTAssertEqual(olderV2Server, false, "nor does a v2 server whose 404 is a problem document")
        XCTAssertNil(dropped, "a dropped read is no answer, so the entry keeps its state")
        XCTAssertNil(unavailable, "a transient server error is no answer either")
        XCTAssertEqual(stub.requests.map(\.path).first, "/api/v2/capabilities/not-interested")
    }

    func testAMissingRouteForAReplacedProfileIsNoAnswer() async throws {
        let stub = APIv2TestStub()
        let api = try await client(stub: stub, profileChangesAfterAnswer: true)
        stub.sequence([.json(404, #"{"type":"about:blank","status":404}"#)])

        let supported = await api.notInterestedListSupported()

        XCTAssertNil(supported, "the 404 answered the replaced profile, so the entry keeps its state")
    }

    func testRealtimeFilterPassesOnlyNotInterestedChangesForTheProfile() throws {
        func frame(_ change: String, profile: String = "p1") throws -> HomeWatchStateRealtime.Frame {
            let json = #"{"type":"event","channel":"user_state","event":"user_state.changed","data":{"profile_id":"\#(profile)","change":"\#(change)"}}"#
            return try JSONDecoder().decode(HomeWatchStateRealtime.Frame.self, from: Data(json.utf8))
        }
        let filter: Set<String> = ["not_interested"]

        XCTAssertTrue(try frame("not_interested").isWatchStateChange(profileID: "p1", changes: filter))
        XCTAssertFalse(try frame("favorite").isWatchStateChange(profileID: "p1", changes: filter))
        XCTAssertFalse(try frame("not_interested", profile: "p2").isWatchStateChange(profileID: "p1", changes: filter))
        XCTAssertTrue(try frame("favorite").isWatchStateChange(profileID: "p1"), "Home still takes every change")
    }

    func testRealtimeChangeNamesTheTitleAndItsState() throws {
        let json = #"{"type":"event","channel":"user_state","event":"user_state.changed","data":{"profile_id":"p1","content_id":"movie:heat","change":"not_interested","not_interested":false}}"#
        let frame = try JSONDecoder().decode(HomeWatchStateRealtime.Frame.self, from: Data(json.utf8))
        XCTAssertEqual(frame.data?.contentID, "movie:heat")
        XCTAssertEqual(frame.data?.notInterested, false)
    }
}

@MainActor
final class NotInterestedListModelTests: XCTestCase {
    private struct Failure: Error {}

    private func item(_ id: String, type: String = "movie") -> BrowseItem {
        BrowseItem(
            contentId: id, type: type, title: id, year: 2001, genres: nil, contentRating: nil,
            advisoryAge: nil, advisorySource: nil, status: nil, ratingImdb: nil, ratingTmdb: nil,
            ratingRtCritic: nil, ratingRtAudience: nil, runtime: nil, originalLanguage: nil,
            studios: nil, networks: nil, showStatus: nil, overview: nil, posterThumbhash: nil,
            backdropThumbhash: nil, addedAt: nil, releaseDate: nil, lastAirDate: nil,
            userState: nil, overlaySummary: nil
        )
    }

    /// Serves `pages` by cursor ("" for the first) and records each read.
    /// A cursor in `parked` waits for `release` before answering, with
    /// the page as it stood when the read started.
    @MainActor
    private final class Server {
        var pages: [String: Result<NotInterestedPage, Error>] = [:]
        var reads: [String?] = []
        var clearOutcome: PersonalStateOutcome = .applied
        var cleared: [String] = []
        var parked: Set<String> = []
        /// The next clear waits for `releaseClear` before answering.
        var parkClear = false
        private var gates: [String: CheckedContinuation<Void, Never>] = [:]
        private var clearGate: CheckedContinuation<Void, Never>?
        /// A wait timed out: nothing parks from then on, so work the test
        /// already started finishes instead of hanging on a gate nobody opens.
        private var abandoned = false

        func waitUntilClearParked(file: StaticString = #filePath, line: UInt = #line) async throws {
            try await waitUntil("the clear to park", file: file, line: line) { clearGate != nil }
        }

        /// Fails the test instead of hanging when a regression never
        /// starts the operation the test waits for: it opens every gate and
        /// throws, which ends the test there.
        func waitUntil(
            _ what: String, timeout: Duration = .seconds(5),
            file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
        ) async throws {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                guard ContinuousClock.now < deadline else {
                    XCTFail("timed out waiting for \(what)", file: file, line: line)
                    abandoned = true
                    for gate in gates.values { gate.resume() }
                    gates = [:]
                    releaseClear()
                    throw CancellationError()
                }
                await Task.yield()
            }
        }

        func releaseClear() {
            clearGate?.resume()
            clearGate = nil
        }

        func clear(_ id: String) async -> PersonalStateOutcome {
            cleared.append(id)
            if parkClear, !abandoned {
                parkClear = false
                await withCheckedContinuation { clearGate = $0 }
            }
            return clearOutcome
        }

        func park(_ cursor: String?) { parked.insert(cursor ?? "") }

        func waitUntilParked(_ cursor: String?, file: StaticString = #filePath, line: UInt = #line) async throws {
            let key = cursor ?? ""
            try await waitUntil("the read of \"\(key)\" to park", file: file, line: line) { gates[key] != nil }
        }

        func release(_ cursor: String?) {
            gates.removeValue(forKey: cursor ?? "")?.resume()
        }

        func read(_ cursor: String?) async throws -> NotInterestedPage {
            reads.append(cursor)
            let key = cursor ?? ""
            let result = pages[key]
            if parked.remove(key) != nil, !abandoned {
                await withCheckedContinuation { gates[key] = $0 }
            }
            guard let result else { throw Failure() }
            return try result.get()
        }
    }

    private func model(_ server: Server) -> NotInterestedListModel {
        NotInterestedListModel(dependencies: .init(
            page: { try await server.read($0) },
            clear: { id, _ in await server.clear(id) }
        ))
    }

    private func ids(_ model: NotInterestedListModel) -> [String] {
        model.items.map(\.contentId)
    }

    func testLoadsThenAppendsTheNextPageWithoutRepeats() async {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: "c2"))
        server.pages["c2"] = .success(.init(items: [item("b"), item("c")], nextCursor: nil))
        let model = model(server)

        await model.loadIfNeeded()
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertTrue(model.hasMore)
        await model.loadMore()

        XCTAssertEqual(ids(model), ["a", "b", "c"])
        XCTAssertFalse(model.hasMore)
        XCTAssertEqual(server.reads, [nil, "c2"])
    }

    func testFirstLoadFailureOffersRetry() async {
        let server = Server()
        let model = model(server)

        await model.loadIfNeeded()
        XCTAssertEqual(model.phase, .failed)

        server.pages[""] = .success(.init(items: [], nextCursor: nil))
        await model.retry()
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertTrue(model.items.isEmpty)
    }

    func testLoadMoreFailureKeepsRowsAndRetries() async {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: "c2"))
        let model = model(server)
        await model.loadIfNeeded()

        await model.loadMore()
        XCTAssertTrue(model.loadMoreFailed)
        XCTAssertEqual(ids(model), ["a"])

        server.pages["c2"] = .success(.init(items: [item("b")], nextCursor: nil))
        await model.loadMore()
        XCTAssertFalse(model.loadMoreFailed)
        XCTAssertEqual(ids(model), ["a", "b"])
    }

    func testRefreshKeepsRetryWhenFocusStaysOnTheLastRow() async {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: "c2"))
        let model = model(server)
        await model.loadIfNeeded()
        await model.loadMore()
        XCTAssertTrue(model.loadMoreFailed)

        // The server recovers. Neither the focused row nor the cursor changes,
        // so tvOS has no new focus event to trigger another prefetch.
        server.pages["c2"] = .success(.init(items: [item("b")], nextCursor: nil))
        await model.refresh()
        XCTAssertEqual(ids(model), ["a"])
        XCTAssertEqual(model.nextCursor, "c2")
        XCTAssertTrue(model.loadMoreFailed, "Retry must stay reachable after a refresh")
        XCTAssertEqual(server.reads, [nil, "c2", nil])

        await model.loadMore()
        XCTAssertEqual(server.reads, [nil, "c2", nil, "c2"])
        XCTAssertEqual(ids(model), ["a", "b"])
        XCTAssertFalse(model.loadMoreFailed)
        XCTAssertFalse(model.hasMore)
    }

    func testRefreshThatReadsPastTheFailedPageResumesPrefetch() async {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: "c2"))
        let model = model(server)
        await model.loadIfNeeded()
        await model.loadMore()
        XCTAssertTrue(model.loadMoreFailed)

        // The first page now has one visible row. Covering both rows during
        // refresh reads the failed page successfully and exposes a new row.
        server.pages[""] = .success(.init(items: [item("b")], nextCursor: "c2"))
        server.pages["c2"] = .success(.init(items: [item("c")], nextCursor: "c3"))
        await model.refresh()
        XCTAssertEqual(ids(model), ["b", "c"])
        XCTAssertEqual(model.nextCursor, "c3")
        XCTAssertFalse(model.loadMoreFailed, "The new last row can trigger prefetch")
        XCTAssertEqual(server.reads, [nil, "c2", nil, "c2"])
    }

    func testRefreshRetiresRetryWhenTheListEnds() async {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: "old"))
        let model = model(server)
        await model.loadIfNeeded()
        await model.loadMore()
        XCTAssertTrue(model.loadMoreFailed)

        server.pages[""] = .success(.init(items: [item("a")], nextCursor: nil))
        await model.refresh()
        XCTAssertFalse(model.hasMore)
        XCTAssertFalse(model.loadMoreFailed)
        XCTAssertEqual(server.reads, [nil, "old", nil])
    }

    func testRefreshCoversThePagesAlreadyShownAndKeepsRowsOnFailure() async {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: "c2"))
        server.pages["c2"] = .success(.init(items: [item("c")], nextCursor: "c3"))
        server.pages["c3"] = .success(.init(items: [item("d")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()
        await model.loadMore()
        XCTAssertEqual(ids(model), ["a", "b", "c"])

        // "b" was cleared on another client.
        server.pages[""] = .success(.init(items: [item("a"), item("c")], nextCursor: "c2'"))
        server.pages["c2'"] = .success(.init(items: [item("d")], nextCursor: nil))
        server.reads = []
        await model.refresh()
        XCTAssertEqual(ids(model), ["a", "c", "d"])
        XCTAssertEqual(server.reads, [nil, "c2'"], "reads until the three shown titles are covered")

        server.pages[""] = .failure(Failure())
        await model.refresh()
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(ids(model), ["a", "c", "d"])
    }

    func testRestoreRemovesTheRowOnlyWhenTheServerApplied() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()

        server.clearOutcome = .failed(nil)
        try await model.restore(XCTUnwrap(model.items.first))
        XCTAssertEqual(ids(model), ["a", "b"])
        XCTAssertEqual(model.restoreFailedId, "a")
        XCTAssertNil(model.notice)

        server.clearOutcome = .applied
        try await model.restore(XCTUnwrap(model.items.first))
        XCTAssertEqual(ids(model), ["b"])
        XCTAssertNil(model.restoreFailedId)
        XCTAssertEqual(server.cleared, ["a", "a"])
    }

    func testHeldRestorePresentsTheNotice() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()
        let owner = CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(serverId: "server", serverURL: "https://marks.example",
                                            credentialGenerationID: UUID()),
            credentialOwner: .persistentServer(serverId: "server"),
            accessToken: "access", profileId: "profile-one", profileToken: nil)
        let held = PersonalStateHeldChange(id: UUID(), owner: owner, target: .notInterested,
                                           contentId: "a", included: false)
        server.clearOutcome = .held(held)

        try await model.restore(XCTUnwrap(model.items.first))

        XCTAssertEqual(ids(model), ["a"])
        XCTAssertEqual(model.notice, .held(held))
    }

    func testChangesElsewhereFollowTheList() async {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()

        await model.markChanged(contentId: "a", marked: false)
        XCTAssertEqual(ids(model), ["b"])
        XCTAssertEqual(server.reads.count, 1, "a clear needs no read")

        server.pages[""] = .success(.init(items: [item("new"), item("b")], nextCursor: nil))
        await model.markChanged(contentId: "new", marked: true)
        XCTAssertEqual(ids(model), ["new", "b"])

        await model.markChanged(contentId: "new", marked: true)
        XCTAssertEqual(server.reads.count, 2, "a title already listed needs no read")
    }

    func testARealtimeClearLeavesAtOnce() async {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()

        model.clearedElsewhere(contentId: "a")

        XCTAssertEqual(ids(model), ["b"], "a re-mark right behind the clear must find the title gone")
    }

    func testTheEchoOfThisListsRestoreNeedsNoRead() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()
        server.parkClear = true
        let a = try XCTUnwrap(model.items.first)
        let restore = Task { await model.restore(a) }
        try await server.waitUntilClearParked()
        // The server applied the clear and reports it to every socket
        // before it answers.
        server.pages[""] = .success(.init(items: [item("b")], nextCursor: nil))
        model.clearedElsewhere(contentId: "a")
        server.releaseClear()
        await restore.value
        // Past the refresh debounce.
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(ids(model), ["b"])
        XCTAssertEqual(server.reads.count, 1, "the list's own clear must not re-read the pages shown")
    }

    func testACancelledTransferIsNotAFailure() async {
        let cancelled = HTTPError.network(underlying: URLError(.cancelled))
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: "more"))
        server.pages["more"] = .failure(cancelled)
        let model = model(server)
        await model.loadIfNeeded()
        await model.loadMore()
        XCTAssertFalse(model.loadMoreFailed, "a page read cancelled with its pane must not leave Retry behind")

        let firstServer = Server()
        firstServer.pages[""] = .failure(cancelled)
        let first = self.model(firstServer)
        await first.loadIfNeeded()
        XCTAssertEqual(first.phase, .loading, "a first read cancelled with its pane is not a failed load")
    }

    func testRefreshAfterRejectedCursorKeepsRetryAtTheSameRow() async {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: "expired"))
        server.pages["expired"] = .failure(APIv2Error.problem(.init(
            type: "invalid_cursor", title: "Invalid cursor", status: 400, detail: "Restart", instance: nil, errors: nil
        )))
        let model = model(server)
        await model.loadIfNeeded()
        await model.loadMore()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: "fresh"))
        await model.refresh()
        XCTAssertTrue(model.loadMoreFailed)
        XCTAssertEqual(model.nextCursor, "fresh")
    }

    func testReturningToPaneDuringCancelledLoadUsesNewTask() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: nil))
        let model = NotInterestedListModel(dependencies: .init(page: { cursor in
            let result = try await server.read(cursor)
            try Task.checkCancellation()
            return result
        }, clear: { _, _ in .skipped }))
        server.park(nil)
        let first = Task { await model.loadIfNeeded() }
        try await server.waitUntilParked(nil)
        first.cancel()
        await model.loadIfNeeded()
        server.release(nil)
        await first.value
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(ids(model), ["a"])
    }

    func testConfirmedMarkSurvivesStaleReadAndFailedFollowUp() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()
        server.pages[""] = .success(.init(items: [], nextCursor: nil))
        server.park(nil)
        let first = Task { await model.refresh() }
        try await server.waitUntilParked(nil)
        server.pages[""] = .failure(Failure())
        await model.markChanged(contentId: "a", marked: true)
        server.release(nil)
        await first.value
        XCTAssertEqual(ids(model), ["a"])
    }

    func testQueuedPagingRunsBeforeAnotherRefresh() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: "more"))
        server.pages["more"] = .success(.init(items: [item("b")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()
        server.park(nil)
        let first = Task { await model.refresh() }
        try await server.waitUntilParked(nil)
        await model.loadMore()
        await model.refresh()
        server.release(nil)
        await first.value
        try await server.waitUntil("the next refresh") { server.reads.count >= 4 }
        XCTAssertEqual(Array(server.reads.prefix(3)), [nil, nil, "more"])
        XCTAssertEqual(ids(model), ["a", "b"])
    }

    func testOverlappingRefreshesPublishAndMakeOneFollowUpRead() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()
        server.pages[""] = .success(.init(items: [item("b")], nextCursor: nil))
        server.park(nil)
        let first = Task { await model.refresh() }
        try await server.waitUntilParked(nil)
        server.pages[""] = .failure(Failure())
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(server.reads.count, 2)
        server.release(nil)
        await first.value
        try await server.waitUntil("the coalesced refresh") { server.reads.count >= 3 }
        XCTAssertEqual(ids(model), ["b"], "A failed follow-up must keep the completed snapshot")
        XCTAssertEqual(server.reads.count, 3)
    }

    func testDelayedSocketClearReconcilesWithTheNewerMark() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()
        // The socket delivers an old clear after the server has already
        // shown us the subsequent mark. No other event follows.
        server.park(nil)
        model.clearedElsewhere(contentId: "a")
        XCTAssertEqual(ids(model), ["b"])
        try await server.waitUntilParked(nil)
        server.release(nil)
        try await server.waitUntil("the authoritative snapshot") { self.ids(model) == ["a", "b"] }
        XCTAssertEqual(server.reads.count, 2)
    }

    func testAMarkDuringARefreshReadsAgain() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()

        // A clear of "a" was missed while the socket was down; the refresh
        // that covers it reads a list without "a". Before it answers,
        // another client marks "a" again.
        server.pages[""] = .success(.init(items: [item("b")], nextCursor: nil))
        server.park(nil)
        let refresh = Task { await model.refresh() }
        try await server.waitUntilParked(nil)
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: nil))
        await model.markChanged(contentId: "a", marked: true)
        server.release(nil)
        await refresh.value

        XCTAssertEqual(ids(model), ["a", "b"], "the older read can't drop the new mark")
    }

    func testARemarkSeenBeforeASlowClearReturnsStaysListed() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()

        // The clear lands on the server but its response is slow. The socket
        // reports it, then another client's re-mark, and the refresh that
        // follows lists "a" again before the clear returns.
        server.parkClear = true
        let first = try XCTUnwrap(model.items.first)
        let restore = Task { await model.restore(first) }
        try await server.waitUntilClearParked()
        model.clearedElsewhere(contentId: "a")
        XCTAssertEqual(ids(model), ["b"])
        await model.refresh()
        XCTAssertEqual(ids(model), ["a", "b"])
        server.releaseClear()
        await restore.value

        XCTAssertEqual(ids(model), ["a", "b"], "the clear's late answer can't drop the newer mark")
    }

    func testLoadMoreDuringAReloadWaitsForTheReloadsCursor() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: "old"))
        server.pages["old"] = .success(.init(items: [item("c")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()

        // Two titles were marked elsewhere; the refresh reads a new first page.
        server.pages[""] = .success(.init(items: [item("x"), item("y")], nextCursor: "new"))
        server.pages["new"] = .success(.init(items: [item("a"), item("b"), item("c")], nextCursor: nil))
        server.park(nil)
        let refresh = Task { await model.refresh() }
        try await server.waitUntilParked(nil)
        await model.loadMore()
        XCTAssertFalse(server.reads.contains("old"), "the replaced list's cursor is never read")

        server.release(nil)
        await refresh.value

        XCTAssertEqual(ids(model), ["x", "y", "a", "b", "c"], "no row is skipped")
        XCTAssertFalse(model.hasMore)
        XCTAssertEqual(server.reads, [nil, nil, "new"])
    }

    func testAReadStartedBeforeAClearCannotBringTheTitleBack() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()

        server.park(nil)
        let refresh = Task { await model.refresh() }
        try await server.waitUntilParked(nil)
        try await model.restore(XCTUnwrap(model.items.first))
        XCTAssertEqual(ids(model), ["b"])
        server.release(nil)
        await refresh.value
        XCTAssertEqual(ids(model), ["b"], "the read answered before the clear landed")

        // A read that starts after the clear is the server's answer: the
        // title was marked again elsewhere.
        await model.refresh()
        XCTAssertEqual(ids(model), ["a", "b"])
    }

    func testAClearDuringALaterRefreshPageStaysCleared() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: "c2"))
        server.pages["c2"] = .success(.init(items: [item("c")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()
        await model.loadMore()
        XCTAssertEqual(ids(model), ["a", "b", "c"])

        // The refresh has its first page, which still lists "a", and is
        // reading the second when "a" is cleared here.
        server.park("c2")
        let refresh = Task { await model.refresh() }
        try await server.waitUntilParked("c2")
        try await model.restore(XCTUnwrap(model.items.first))
        XCTAssertEqual(ids(model), ["b", "c"])
        server.release("c2")
        await refresh.value

        XCTAssertEqual(ids(model), ["b", "c"], "the page read before the clear can't bring it back")
    }

    func testARefreshCountsOnlyTitlesThatSurviveAClear() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("b"), item("c")], nextCursor: "c2"))
        server.pages["c2"] = .success(.init(items: [item("d")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()
        await model.loadMore()
        XCTAssertEqual(ids(model), ["b", "c", "d"])

        // "a" was marked elsewhere. The refresh's first page lists it, and
        // another client clears it while the second page is reading.
        server.pages[""] = .success(.init(items: [item("a"), item("b")], nextCursor: "r2"))
        server.pages["r2"] = .success(.init(items: [item("c")], nextCursor: "r3"))
        server.pages["r3"] = .success(.init(items: [item("d")], nextCursor: nil))
        server.park("r2")
        let refresh = Task { await model.refresh() }
        try await server.waitUntilParked("r2")
        model.clearedElsewhere(contentId: "a")
        server.release("r2")
        await refresh.value

        XCTAssertEqual(ids(model), ["b", "c", "d"], "the cleared title doesn't count toward the rows shown")
        XCTAssertFalse(model.hasMore)
    }

    func testPagesThatAddNoRowKeepPaging() async {
        let server = Server()
        server.pages[""] = .success(.init(items: [], nextCursor: "c2"))
        server.pages["c2"] = .success(.init(items: [], nextCursor: "c3"))
        server.pages["c3"] = .success(.init(items: [item("a")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.hasMore)

        await model.loadMore()

        XCTAssertEqual(ids(model), ["a"], "an empty page leaves no new row to ask for the next one")
        XCTAssertFalse(model.hasMore)
        XCTAssertEqual(server.reads, [nil, "c2", "c3"])
    }

    func testABatchOfEmptyPagesOffersRetry() async {
        let server = Server()
        server.pages[""] = .success(.init(items: [], nextCursor: "c1"))
        let budget = NotInterestedListModel.refreshPageBudget
        for n in 1...budget {
            server.pages["c\(n)"] = .success(.init(items: [], nextCursor: "c\(n + 1)"))
        }
        server.pages["c\(budget + 1)"] = .success(.init(items: [item("a")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()

        await model.loadMore()
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.hasMore)
        XCTAssertTrue(model.loadMoreFailed, "a footer nothing asks again would spin forever")

        await model.loadMore()
        XCTAssertEqual(ids(model), ["a"])
        XCTAssertFalse(model.loadMoreFailed)
    }

    func testEmptyRefreshOffersRetryAtTheNextUnreadPage() async {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("old")], nextCursor: "old-page"))
        let model = model(server)
        await model.loadIfNeeded()

        let budget = NotInterestedListModel.refreshPageBudget
        for n in 0..<budget {
            server.pages[n == 0 ? "" : "c\(n)"] = .success(.init(items: [], nextCursor: "c\(n + 1)"))
        }
        server.pages["c\(budget)"] = .success(.init(items: [item("visible")], nextCursor: nil))
        await model.refresh()

        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.loadMoreFailed, "A mounted footer cannot start another read when the last row disappears")
        XCTAssertEqual(model.nextCursor, "c\(budget)")
        await model.loadMore()
        XCTAssertEqual(ids(model), ["visible"])
        XCTAssertFalse(model.loadMoreFailed)
        XCTAssertFalse(model.hasMore)
    }

    func testClearingTheLastRowReadsTheNextPage() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: "c2"))
        server.pages["c2"] = .success(.init(items: [item("b")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()

        try await model.restore(XCTUnwrap(model.items.first))

        XCTAssertEqual(ids(model), ["b"], "no row is left on screen to ask for the next page")
        XCTAssertEqual(server.reads, [nil, "c2"])
    }

    func testAPageReadSupersededByAFailedRefreshIsReadAgain() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: "c2"))
        server.pages["c2"] = .success(.init(items: [item("b")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()

        // The footer asked for the next page; a change elsewhere starts a
        // refresh before it answers, and the refresh fails.
        server.park("c2")
        let loadMore = Task { await model.loadMore() }
        try await server.waitUntilParked("c2")
        server.pages[""] = .failure(Failure())
        await model.refresh()
        server.release("c2")
        await loadMore.value

        XCTAssertEqual(ids(model), ["a", "b"], "the footer already on screen won't ask again")
        XCTAssertFalse(model.hasMore)
    }

    func testPagingQueuedByACancelledReloadRunsAfterTheNextOne() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: "c2"))
        server.pages["c2"] = .success(.init(items: [item("b")], nextCursor: nil))
        // Reads honour cancellation the way URLSession does.
        let model = NotInterestedListModel(dependencies: .init(page: { cursor in
            let result = try await server.read(cursor)
            try Task.checkCancellation()
            return result
        }, clear: { _, _ in .skipped }))
        await model.loadIfNeeded()

        server.park("c2")
        let loadMore = Task { await model.loadMore() }
        try await server.waitUntilParked("c2")
        // The pane's reload takes over the page read, then the pane goes away.
        server.park(nil)
        let reload = Task { await model.loadIfNeeded() }
        try await server.waitUntilParked(nil)
        reload.cancel()
        server.release(nil)
        await reload.value
        server.release("c2")
        await loadMore.value

        // The pane comes back.
        await model.loadIfNeeded()
        XCTAssertEqual(ids(model), ["a", "b"], "the queued page must still be read")
    }

    func testAPaneThatLeftDuringAReloadSchedulesNoFollowUp() async throws {
        let server = Server()
        server.pages[""] = .success(.init(items: [item("a")], nextCursor: nil))
        let model = model(server)
        await model.loadIfNeeded()

        server.park(nil)
        let reload = Task { await model.refresh() }
        try await server.waitUntilParked(nil)
        // An event asks for a follow-up, then the pane disappears.
        await model.refresh()
        model.cancelScheduledRefresh()
        server.release(nil)
        await reload.value
        // Past the refresh debounce.
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(server.reads.count, 2, "a pane that left needs no follow-up read")
    }

    func testSubtitleShowsYearAndKind() {
        AppLanguage.inEnglish {
            XCTAssertEqual(item("m").notInterestedSubtitle, "2001 · Movie")
            XCTAssertEqual(item("s", type: "series").notInterestedSubtitle, "2001 · Series")
        }
    }
}
