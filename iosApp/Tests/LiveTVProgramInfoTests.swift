import XCTest
@testable import Silo

/// What the details of a program show, from answers a server gives today and
/// from ones with every member. The guide data is made up.
@MainActor
final class LiveTVProgramInfoTests: XCTestCase {
    private static let slot = #""id":"p1","channel_id":"c1","start_at":"2026-01-02T18:00:00Z","end_at":"2026-01-02T19:00:00Z","title":"Harbor Lights""#

    private func details(_ members: String = "") throws -> LiveTVProgramDetails {
        try HTTPClient.makeJSONDecoder(artworkServerURL: URL(string: "https://silo.example"))
            .decode(LiveTVProgramDetails.self, from: Data("{\(Self.slot)\(members)}".utf8))
    }

    private func info(_ members: String, isLive: Bool = true) throws -> LiveTVProgramInfo {
        let details = try details(members)
        return LiveTVProgramInfo(program: details.program, details: details, summary: details.summary, isLive: isLive)
    }

    private let format = LiveTVFormat(zone: .gmt, locale: Locale(identifier: "en_US"))

    func testAProgramWithOnlyATitleAndADescriptionHasNothingElseToShow() throws {
        let info = try info(#","description":"A storm nears.","categories":[],"is_live":false,"is_new":false"#)
        XCTAssertNil(format.facts(info))
        XCTAssertNil(info.kind)
        XCTAssertNil(info.starRating)
        XCTAssertFalse(LiveTVProgramCredits.hasContent(info))
    }

    func testBlankMembersShowNothing() throws {
        let info = try info(#","categories":[" ",""],"rating":"","star_rating":" ","credits":[{"role":"actor","name":" "}]"#)
        XCTAssertNil(format.facts(info))
        XCTAssertNil(info.starRating)
        XCTAssertFalse(LiveTVProgramCredits.hasContent(info))
    }

    func testEveryGenreShowsOnceAndNotAgainAfterTheKind() throws {
        let info = try info(#","kind":"movie","categories":["Movie","Drama","Mystery","drama","Crime"],"year":1995,"rating":"PG","is_repeat":true"#)
        XCTAssertEqual(format.facts(info), ["Drama", "Mystery", "Crime", "1995", "PG", "Repeat"].joined(separator: "\u{00A0}· "))
    }

    func testTheProgramHasTheGenresItsSummaryLeavesOut() throws {
        let summary = #","summary":{"media_item_id":"m1","genres":["A","B","C","D"]}"#
        XCTAssertEqual(try info(#","categories":["A","B","C","D","E","F"]"# + summary, isLive: false).genres, ["A", "B", "C", "D", "E", "F"])
        let short = #","summary":{"media_item_id":"m1","genres":["Drame"]}"#
        XCTAssertEqual(try info(#","categories":["Drama"]"# + short, isLive: false).genres, ["Drame"])
    }

    func testAnEpisodesTitleComesFromItsSummaryFirst() throws {
        let members = #","season_number":2,"episode_number":5,"subtitle":"Landfall""#
        let plain = try details(members)
        XCTAssertEqual(format.episodeLine(plain.program, summary: nil), format.episodeLine(plain.program))
        let read = try details(members + #","summary":{"media_item_id":"m1","type":"episode","series_title":"S","title":"Terre en vue"}"#)
        XCTAssertEqual(format.episodeLine(read.program, summary: read.summary)?.hasSuffix(" · Terre en vue"), true)
        // A movie's title is the heading already.
        let movie = try details(#","summary":{"media_item_id":"m1","type":"movie","title":"Harbor Lights"}"#)
        XCTAssertNil(format.episodeLine(movie.program, summary: movie.summary))
    }

    func testALongDescriptionIsReadInPartsWithNothingLeftOut() {
        let short = String(repeating: "A storm nears. ", count: 20).trimmingCharacters(in: .whitespaces)
        XCTAssertEqual(LiveTVReadingParts.split(short), [short])
        let long = String(repeating: "A storm nears the harbor. ", count: 190).trimmingCharacters(in: .whitespaces)
        for text in [long, String(repeating: "嵐が港に近づく。", count: 600), String(repeating: "x", count: 5000)] {
            let parts = LiveTVReadingParts.split(text)
            XCTAssertGreaterThan(parts.count, 5)
            XCTAssertLessThanOrEqual(parts.map(\.count).max() ?? 0, LiveTVReadingParts.longest * 3 / 2)
            XCTAssertEqual(parts.joined().filter { !$0.isWhitespace }, text.filter { !$0.isWhitespace })
        }
        XCTAssertTrue(LiveTVReadingParts.split(long).allSatisfy { $0.hasPrefix("A storm") && $0.hasSuffix("harbor.") })
    }

    func testPeopleAreGroupedByRoleAndAnUnknownRoleIsLeftOut() throws {
        let info = try info(#"""
        ,"credits":[{"role":"director","name":"Dee Director"},{"role":"actor","name":"Ann Actor","character":"Captain Rowe"},
        {"role":"stunts","name":"Sam Stunt"},{"role":"actor","name":"Bo Player"}]
        """#)
        XCTAssertEqual(info.people.map(\.role), [.director, .actor])
        XCTAssertEqual(info.people[1].members.map(\.name), ["Ann Actor", "Bo Player"])
        XCTAssertTrue(info.people[1].namesCharacters)
        XCTAssertFalse(info.people[0].namesCharacters)
    }

    func testAFullDateStandsInPlaceOfTheYear() throws {
        let episode = try info(#","year":2008,"air_date":"2008-01-20""#)
        XCTAssertEqual(episode.airDate, "2008-01-20")
        XCTAssertNil(episode.year)
        let movie = try info(#","kind":"movie","year":1995,"release_date":"1995-06-30""#)
        XCTAssertEqual(movie.releaseDate, "1995-06-30")
        XCTAssertNil(movie.year)
        // A guide's date says less about anything else.
        let other = try info(#","kind":"documentary","year":1995,"release_date":"1995-06-30""#)
        XCTAssertNil(other.releaseDate)
        XCTAssertEqual(other.year, 1995)
        let scheduled = try info(#","year":1995,"release_date":"1995-06-30""#, isLive: false)
        XCTAssertEqual(scheduled.releaseDate, "1995-06-30")
        // No such day.
        let broken = try info(#","year":2008,"air_date":"2008-02-31""#)
        XCTAssertNil(broken.airDate)
        XCTAssertEqual(broken.year, 2008)
    }

    #if os(tvOS)
    private func card(_ program: LiveTVProgram) -> LiveTVOnNowCard {
        LiveTVOnNowCard(LiveTVOnNowItem(channel: LiveTVChannel(id: "c1", name: "Harbor One"), now: LiveTVOnNowSlot(program: program)))
    }

    func testTheGuidesHeaderSaysAFullDateInPlaceOfTheYear() throws {
        // An episode the guide does not number, so its card has a year.
        let program = try details(#","kind":"series","subtitle":"The Lamp Room","categories":["Drama"],"year":2008"#).program
        let card = self.card(program)
        XCTAssertEqual(format.tvCardFacts(card, expanded: true), "The Lamp Room · Drama · 2008")
        XCTAssertEqual(
            format.tvCardFacts(card, expanded: true, airDate: "2008-01-20"),
            "The Lamp Room · Drama · Aired January 20, 2008"
        )
    }

    func testAPosterStandsInOnlyWhereThereIsNoOtherPicture() throws {
        func poster(_ members: String) throws -> String? {
            let read = try details(members + #","poster_url":"https://silo.example/p""#)
            return card(read.program).withPoster(read.posterUrl).posterUrl
        }
        XCTAssertEqual(try poster(""), "https://silo.example/p")
        XCTAssertNil(try poster(#","image_url":"https://silo.example/w""#))
    }
    #endif

    func testAPosterIsResolvedAgainstTheServerLikeThePicture() throws {
        let details = try details(#","image_url":"/api/v2/tv/a","poster_url":"/api/v2/tv/b""#)
        XCTAssertEqual(details.program.imageUrl, "https://silo.example/api/v2/tv/a")
        XCTAssertEqual(details.posterUrl, "https://silo.example/api/v2/tv/b")
    }

    // MARK: Loading

    private func store(answering details: LiveTVProgramDetails) -> LiveTVStore {
        var service = LiveTVService.live
        service.program = { _ in details }
        return LiveTVStore(service: service, scheduler: LiveTVManualScheduler())
    }

    func testTheLibrarysOwnSummarySavesTheItemRead() async throws {
        let answer = try details(#","media_item_id":"m1","description":"From the library.","summary":{"media_item_id":"m1","poster_url":"https://silo.example/p"}"#)
        var reads = 0
        let model = LiveTVProgramDetailModel { _ in
            reads += 1
            throw LiveTVFixtures.notFound
        }
        await model.load(programId: "p1", store: store(answering: answer))
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(model.contentId, "m1")
        XCTAssertEqual(model.overview, "From the library.")
        XCTAssertEqual(model.poster?.url, "https://silo.example/p")
    }

    func testAnOlderServersProgramReadsItsItemAndAWithheldOneHasNoWayToTheLibrary() async throws {
        let answer = try details(#","media_item_id":"m1""#)
        var reads: [String] = []
        let model = LiveTVProgramDetailModel {
            reads.append($0)
            throw LiveTVFixtures.notFound
        }
        await model.load(programId: "p1", store: store(answering: answer))
        XCTAssertEqual(reads, ["m1"])
        XCTAssertNil(model.contentId)
        XCTAssertNil(model.overview)
    }
}
