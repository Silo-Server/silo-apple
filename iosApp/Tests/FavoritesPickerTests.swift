import Foundation
import XCTest
@testable import Silo

/// Pick favorites: what Done sends, how a lost or short answer is settled
/// without resending, and when the introduction's task is answered.
@MainActor
final class FavoritesPickerTests: XCTestCase {
    /// An in-memory server: pages of cards, a favorites set, and a log.
    final class Server: FavoritesPickerAPI, @unchecked Sendable {
        var pages: [TasteSeedPage] = []
        var favorites: Set<String> = []
        var events: [String] = []
        /// The next submission is applied but its answer is lost.
        var loseNextAnswer = false
        /// Membership reads fail.
        var membershipFails = false
        /// The next removal is sent but its answer is lost.
        var holdNextRemoval = false

        func tasteSeedItems(cursor: String?, limit: Int) async throws -> TasteSeedPage {
            let index = Int(cursor ?? "0") ?? 0
            events.append("page:\(index):\(limit)")
            return pages[index]
        }

        func submitTasteSeed(ids: [String]) async throws -> Int {
            events.append("seed:\(ids.joined(separator: ","))")
            let added = ids.filter { favorites.insert($0).inserted }.count
            if loseNextAnswer {
                loseNextAnswer = false
                throw URLError(.timedOut)
            }
            return added
        }

        func removeFavorite(id: String) async throws {
            events.append("remove:\(id)")
            if holdNextRemoval {
                holdNextRemoval = false
                throw URLError(.timedOut)
            }
            favorites.remove(id)
        }

        func releaseHold(id: String) async { events.append("release:\(id)") }

        func isFavorite(id: String) async throws -> Bool {
            events.append("check:\(id)")
            if membershipFails { throw URLError(.notConnectedToInternet) }
            return favorites.contains(id)
        }

        func recordFavoritesAnswered() async throws { events.append("task:favorites:answered") }
    }

    private func item(_ id: String, favorite: Bool = false, genres: [String] = ["Drama"]) throws -> BrowseItem {
        let json: [String: Any] = [
            "content_id": id, "type": "movie", "title": "Title \(id)", "year": 2001, "genres": genres,
            "user_state": ["played": false, "is_favorite": favorite, "in_watchlist": false],
        ]
        return try HTTPClient.makeJSONDecoder().decode(BrowseItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func server(_ cards: [BrowseItem], more: Bool = false) -> Server {
        let server = Server()
        server.pages = [TasteSeedPage(items: cards, nextCursor: more ? "1" : nil)]
        server.favorites = Set(cards.filter { $0.userState?.isFavorite == true }.map(\.contentId))
        return server
    }

    func testDoneNeedsThreePicksAndSendsOnlyTheChanges() async throws {
        let cards = try ["a", "b", "c", "d"].map { try item($0) } + [try item("f", favorite: true)]
        let server = server(cards)
        let model = FavoritesPickerModel(api: server)
        await model.load()
        XCTAssertEqual(server.events, ["page:0:30"])
        // An existing favorite counts as a pick.
        XCTAssertEqual(model.selected.map(\.contentId), ["f"])
        model.toggle(cards[0])
        XCTAssertFalse(model.isReady)
        let early = await model.save()
        XCTAssertFalse(early)
        model.toggle(cards[1])
        XCTAssertTrue(model.isReady)

        let saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertTrue(model.addedAny)
        XCTAssertEqual(Array(server.events.dropFirst()), ["seed:a,b", "task:favorites:answered"])
    }

    func testUnpickingAFavoriteRemovesItAfterTheAdditions() async throws {
        let cards = try ["a", "b", "c"].map { try item($0) } + [try item("f", favorite: true)]
        let server = server(cards)
        let model = FavoritesPickerModel(api: server)
        await model.load()
        model.toggle(cards[3])
        for card in cards.prefix(3) { model.toggle(card) }
        let saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(Array(server.events.dropFirst()), ["seed:a,b,c", "task:favorites:answered", "remove:f"])
    }

    /// A short count (a title was already a favorite elsewhere) is settled
    /// by reading membership, not by failing.
    func testAShortCountIsSettledByMembership() async throws {
        let cards = try ["a", "b", "c"].map { try item($0) }
        let server = server(cards)
        server.favorites = ["b"]
        let model = FavoritesPickerModel(api: server)
        await model.load()
        for card in cards { model.toggle(card) }
        let saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertEqual(Array(server.events.dropFirst()),
                       ["seed:a,b,c", "task:favorites:answered", "check:a", "release:a",
                        "check:b", "release:b", "check:c", "release:c"])
    }

    /// A short count whose check then fails keeps the batch locked, so a
    /// retry checks instead of resending.
    func testAShortCountWithAFailedCheckIsNotResent() async throws {
        let cards = try ["a", "b", "c"].map { try item($0) }
        let server = server(cards)
        server.favorites = ["b"]
        server.membershipFails = true
        let model = FavoritesPickerModel(api: server)
        await model.load()
        for card in cards { model.toggle(card) }
        let first = await model.save()
        XCTAssertFalse(first)
        XCTAssertEqual(model.lockedIds, ["a", "b", "c"])
        server.membershipFails = false
        server.events.removeAll()
        let second = await model.save()
        XCTAssertTrue(second)
        XCTAssertFalse(server.events.contains { $0.hasPrefix("seed:") })
    }

    /// A removal with no answer is settled by membership and its hold
    /// released, so the next Done isn't blocked.
    func testAHeldRemovalIsSettledAndReleased() async throws {
        let cards = try ["a", "b", "c"].map { try item($0) } + [try item("f", favorite: true)]
        let server = server(cards)
        server.holdNextRemoval = true
        let model = FavoritesPickerModel(api: server)
        await model.load()
        model.toggle(cards[3])
        for card in cards.prefix(3) { model.toggle(card) }
        let first = await model.save()
        XCTAssertFalse(first)
        // The removal didn't land: the check found it still a favorite.
        XCTAssertTrue(server.events.contains("release:f"))
        XCTAssertTrue(model.lockedIds.isEmpty)
        let second = await model.save()
        XCTAssertTrue(second)
        XCTAssertEqual(server.events.filter { $0 == "remove:f" }.count, 2)
        XCTAssertFalse(server.favorites.contains("f"))
    }

    /// Browsing keeps adding batches as the grid reaches its end.
    func testBrowsingAddsBatchUntilTheCatalogEnds() async throws {
        let server = Server()
        let all = try (0..<150).map { try item("c\($0)") }
        server.pages = [TasteSeedPage(items: Array(all[0..<30]), nextCursor: "1"),
                        TasteSeedPage(items: Array(all[30..<90]), nextCursor: "2"),
                        TasteSeedPage(items: Array(all[90..<150]), nextCursor: nil)]
        let model = FavoritesPickerModel(api: server)
        await model.load()
        XCTAssertEqual(model.cards.count, 30)
        await model.browseMore()
        XCTAssertEqual(model.cards.count, 60)
        await model.browseMore()
        XCTAssertEqual(model.cards.count, 90)
        while model.moreToBrowse { await model.browseMore() }
        XCTAssertEqual(model.cards.count, 150)
        XCTAssertTrue(model.reachedEnd)
    }

    /// A lost answer locks the titles until membership settles them, and a
    /// retry doesn't resend what the server added.
    func testALostAnswerIsNotResent() async throws {
        let cards = try ["a", "b", "c"].map { try item($0) }
        let server = server(cards)
        server.loseNextAnswer = true
        server.membershipFails = true
        let model = FavoritesPickerModel(api: server)
        await model.load()
        for card in cards { model.toggle(card) }
        let first = await model.save()
        XCTAssertFalse(first)
        XCTAssertNotNil(model.saveError)
        XCTAssertEqual(model.lockedIds, ["a", "b", "c"])
        // Locked titles can't be toggled meanwhile.
        model.toggle(cards[0])
        XCTAssertTrue(model.isSelected("a"))

        server.membershipFails = false
        server.events.removeAll()
        let second = await model.save()
        XCTAssertTrue(second)
        XCTAssertTrue(model.lockedIds.isEmpty)
        XCTAssertFalse(server.events.contains { $0.hasPrefix("seed:") })
        XCTAssertEqual(Set(server.events), ["check:a", "check:b", "check:c", "release:a", "release:b", "release:c",
                                            "task:favorites:answered"])
        XCTAssertTrue(model.addedAny)
    }

    func testNothingChangedSavesNothing() async throws {
        let cards = try ["a", "b", "c"].map { try item($0, favorite: true) }
        let server = server(cards)
        let model = FavoritesPickerModel(api: server)
        await model.load()
        XCTAssertTrue(model.isReady)
        let saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertFalse(model.addedAny)
        XCTAssertEqual(server.events, ["page:0:30"])
    }

    /// Refine opens rounds of twelve, as many as the library can fill.
    func testRefineOpensRoundsTheLibraryCanFill() async throws {
        let cards = try (0..<40).map { try item("c\($0)", genres: [$0 % 2 == 0 ? "Drama" : "Comedy"]) }
        let server = server(cards)
        let model = FavoritesPickerModel(api: server)
        await model.load()
        XCTAssertEqual(model.cards.count, 30)
        for card in cards.prefix(3) { model.toggle(card) }
        XCTAssertTrue(model.canRefine)
        // 37 unpicked cards, ten of them off the grid: one round of fresh
        // cards, topped up from the grid, then grid leftovers.
        await model.refine()
        XCTAssertEqual(model.rounds.count, 1)
        XCTAssertEqual(model.cards.count, TasteSeedRanking.roundSize)
        XCTAssertTrue(Set(model.cards.map(\.contentId)).isDisjoint(with: ["c0", "c1", "c2"]))
        model.backFromRound()
        XCTAssertNil(model.currentRound)
        XCTAssertEqual(model.selected.count, 3)
    }

    func testAnEmptyServerShowsTheEmptyState() async throws {
        let server = server([])
        let model = FavoritesPickerModel(api: server)
        await model.load()
        XCTAssertTrue(model.isEmpty)
    }

    /// A page that hydrates to nothing is followed until a card shows.
    func testEmptyPagesAreFollowedToTheFirstCard() async throws {
        let server = Server()
        server.pages = [TasteSeedPage(items: [], nextCursor: "1"),
                        TasteSeedPage(items: [try item("a")], nextCursor: nil)]
        let model = FavoritesPickerModel(api: server)
        await model.load()
        XCTAssertEqual(server.events, ["page:0:30", "page:1:60"])
        XCTAssertEqual(model.cards.map(\.contentId), ["a"])
        XCTAssertFalse(model.isEmpty)
    }
}
