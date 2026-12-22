import Foundation
import XCTest
@testable import Silo

/// The favorites picker orders cards exactly as the web picker does, for
/// the same library and picks (vectors from the web's own code; see
/// Fixtures/TasteSeed/SOURCE).
final class TasteSeedRankingTests: XCTestCase {
    private struct Vectors: Decodable {
        struct Round: Decodable { let ids: [String]; let genres: [String] }
        struct Case: Decodable {
            let items: [BrowseItem]
            let picks: [String]
            let browse: [String]
            let rounds: [Round]
        }
        let roundSize: Int
        let cases: [Case]
    }

    private func vectors() throws -> Vectors {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "taste-seed-ranking-vectors", withExtension: "json"))
        return try HTTPClient.makeJSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }

    func testBrowsingAndRoundsMatchTheWebPicker() throws {
        let vectors = try vectors()
        XCTAssertEqual(vectors.roundSize, TasteSeedRanking.roundSize)
        XCTAssertEqual(vectors.cases.count, 40)
        for (index, vector) in vectors.cases.enumerated() {
            let byId = Dictionary(uniqueKeysWithValues: vector.items.map { ($0.contentId, $0) })
            let picks = vector.picks.compactMap { byId[$0] }
            let candidates = vector.items.filter { !vector.picks.contains($0.contentId) }
            XCTAssertEqual(TasteSeedRanking.browseBatch(candidates, picks: picks, size: 30).map(\.contentId),
                           vector.browse, "browse, case \(index)")
            var rounds: [TasteSeedRanking.Round] = []
            var pool = candidates
            for (step, expected) in vector.rounds.enumerated() {
                let next = TasteSeedRanking.round(pool, picks: picks, previous: rounds)
                XCTAssertEqual(next.ids, expected.ids, "round \(step + 1) cards, case \(index)")
                XCTAssertEqual(next.genres, expected.genres, "round \(step + 1) genres, case \(index)")
                rounds.append(next)
                pool = pool.filter { !next.ids.contains($0.contentId) }
            }
        }
    }

    func testAnimeIsRecognizedByGenreOrJapaneseAnimation() throws {
        func item(_ genres: [String], language: String?) throws -> BrowseItem {
            var json: [String: Any] = ["content_id": "x", "type": "movie", "title": "X", "genres": genres]
            if let language { json["original_language"] = language }
            return try HTTPClient.makeJSONDecoder().decode(BrowseItem.self, from: JSONSerialization.data(withJSONObject: json))
        }
        XCTAssertTrue(TasteSeedRanking.isAnime(try item([" Anime "], language: "en")))
        XCTAssertTrue(TasteSeedRanking.isAnime(try item(["Animation"], language: "JPN")))
        XCTAssertFalse(TasteSeedRanking.isAnime(try item(["Animation"], language: "fr")))
        XCTAssertFalse(TasteSeedRanking.isAnime(try item(["Drama"], language: "ja")))
    }
}
