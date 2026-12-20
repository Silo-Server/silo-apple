import XCTest
@testable import Silo

final class BookDetailPresentationTests: XCTestCase {

    // MARK: - Primary play decision

    #if !os(tvOS)
    /// The book's live session wins over the page's stale payload: a playing
    /// book reopens its player, a paused one resumes, a finished one
    /// restarts. Another book's session leaves the page's own action.
    func testPrimaryPlayFollowsTheBooksLiveSession() {
        func decision(
            active: String?,
            playing: Bool = false,
            at time: Double = 120,
            fallback: BookDetailPresentation.PrimaryAction = .resume(at: 120)
        ) -> AudiobookPrimaryTapDecision {
            AudiobookPrimaryTapDecision.resolve(
                contentId: "book-1",
                activeContentId: active,
                isActivePlaying: playing,
                activeCurrentTime: time,
                activeDuration: 3_600,
                fallbackAction: fallback
            )
        }

        XCTAssertEqual(decision(active: "book-1", playing: true), .showFullPlayer)
        XCTAssertEqual(decision(active: "book-1"), .resumeAndShowFullPlayer)
        XCTAssertEqual(decision(active: "book-1", at: 3_599), .startPlayback(restart: true))
        XCTAssertEqual(decision(active: "book-2", playing: true, fallback: .playAgain), .startPlayback(restart: true))
        XCTAssertEqual(decision(active: nil), .startPlayback(restart: false))
    }
    #endif

    // MARK: - Hero metadata

    func testSeriesBookLeadsSourceTokensWithItsSeriesPosition() throws {
        let detail = try audiobook(
            title: "Stormlight Archive 5 - Wind and Truth (5 of 5)",
            extra: #""genres":["Fantasy","Epic"],"year":2024,"#,
            audiobook: #""series":{"name":"Stormlight Archive","entries":[{"content_id":"book","title":"Wind and Truth","series_index":5}]},"total_duration_seconds":162000"#
        )
        let presentation = BookDetailPresentation(detail: detail, isMarkedFinished: false)

        XCTAssertEqual(presentation.title, "Wind and Truth")
        XCTAssertEqual(presentation.sourceTokens, ["Stormlight Archive · Book 5 of 5"])
        XCTAssertEqual(presentation.factsTokens, ["2024", "45h"])
    }

    func testStandaloneBookShowsItsLeadGenre() throws {
        let presentation = BookDetailPresentation(
            detail: try audiobook(title: "Project Hail Mary", extra: #""genres":["Science Fiction","Adventure"],"#),
            isMarkedFinished: false
        )

        XCTAssertEqual(presentation.sourceTokens, ["Science Fiction"])
    }

    func testStandaloneBookWithoutGenresHasNoSourceTokens() throws {
        let presentation = BookDetailPresentation(
            detail: try audiobook(title: "Project Hail Mary"),
            isMarkedFinished: false
        )

        XCTAssertEqual(presentation.sourceTokens, [])
        XCTAssertEqual(presentation.factsTokens, [])
    }

    func testCreditTextNamesAuthorsThenNarrators() throws {
        let detail = try audiobook(
            title: "Wind and Truth",
            audiobook: #""authors":[{"name":"Brandon Sanderson"}],"narrators":[{"name":"Michael Kramer"},{"name":"Kate Reading"}]"#
        )
        let presentation = BookDetailPresentation(detail: detail, isMarkedFinished: false)

        XCTAssertEqual(presentation.creditText, "By Brandon Sanderson · Narrated by Michael Kramer & Kate Reading")
    }

    func testCreditTextIsNilWithoutPeople() throws {
        let presentation = BookDetailPresentation(
            detail: try audiobook(title: "Anonymous"),
            isMarkedFinished: false
        )

        XCTAssertNil(presentation.creditText)
    }

    // MARK: - Primary action

    func testInProgressBookResumesWithTimeLeftAndProgress() throws {
        let detail = try audiobook(
            title: "Book",
            extra: #""user_data":{"played":false,"position_seconds":3600},"#,
            audiobook: #""total_duration_seconds":14400"#
        )
        let presentation = BookDetailPresentation(detail: detail, isMarkedFinished: false)

        XCTAssertEqual(presentation.primaryAction, .resume(at: 3600))
        XCTAssertEqual(presentation.primaryLabel, "Resume · 3h left")
        XCTAssertEqual(presentation.primaryIcon, "play.fill")
        XCTAssertEqual(try XCTUnwrap(presentation.resumeFraction), 0.25, accuracy: 0.0001)
    }

    func testMarkingFinishedTurnsPlayIntoPlayAgainBeforeReload() throws {
        // The payload still says unplayed; the live Finished toggle wins.
        let detail = try audiobook(
            title: "Book",
            extra: #""user_data":{"played":false},"#,
            audiobook: #""total_duration_seconds":14400"#
        )

        let unfinished = BookDetailPresentation(detail: detail, isMarkedFinished: false)
        XCTAssertEqual(unfinished.primaryAction, .play)
        XCTAssertEqual(unfinished.primaryLabel, "Play")
        XCTAssertNil(unfinished.resumeFraction)

        let finished = BookDetailPresentation(detail: detail, isMarkedFinished: true)
        XCTAssertEqual(finished.primaryAction, .playAgain)
        XCTAssertEqual(finished.primaryLabel, "Play Again")
        XCTAssertEqual(finished.primaryIcon, "arrow.counterclockwise")
    }

    func testMarkingAPartlyListenedBookFinishedOffersPlayAgain() throws {
        let detail = try audiobook(
            title: "Book",
            extra: #""user_data":{"played":false,"position_seconds":3600},"#,
            audiobook: #""total_duration_seconds":14400"#
        )
        let presentation = BookDetailPresentation(detail: detail, isMarkedFinished: true)

        XCTAssertEqual(presentation.primaryAction, .playAgain)
        XCTAssertNil(presentation.resumeFraction)
    }

    func testRelistenOfAPlayedBookStillResumes() throws {
        let detail = try audiobook(
            title: "Book",
            extra: #""user_data":{"played":true,"position_seconds":3600},"#,
            audiobook: #""total_duration_seconds":14400"#
        )
        let presentation = BookDetailPresentation(detail: detail, isMarkedFinished: true)

        XCTAssertEqual(presentation.primaryAction, .resume(at: 3600))
    }

    func testStaleShortServerTotalDoesNotEndTheBookEarly() throws {
        // The server says 1h, but the two parts run 2h; 90 minutes in is mid-book.
        let detail = try audiobook(
            title: "Book",
            extra: #""user_data":{"played":false,"position_seconds":5400},"versions":[{"file_id":1,"duration":3600,"codec_audio":"aac"},{"file_id":2,"duration":3600,"codec_audio":"aac"}],"#,
            audiobook: #""total_duration_seconds":3600"#
        )
        let presentation = BookDetailPresentation(detail: detail, isMarkedFinished: false)

        XCTAssertEqual(presentation.totalDurationSeconds, 7200)
        XCTAssertEqual(presentation.primaryAction, .resume(at: 5400))
    }

    func testStaleLongerWatchDurationDoesNotOfferResumePastPlayableParts() throws {
        // Two 1h parts (2h playable) with no audiobook total, and a stale 3h
        // user_data duration: a 2h05m position is at/past the playable end.
        let detail = try audiobook(
            title: "Book",
            extra: #""user_data":{"played":false,"position_seconds":7500,"duration_seconds":10800},"versions":[{"file_id":1,"duration":3600,"codec_audio":"aac"},{"file_id":2,"duration":3600,"codec_audio":"aac"}],"#,
            audiobook: ""
        )
        let presentation = BookDetailPresentation(detail: detail, isMarkedFinished: false)

        XCTAssertEqual(presentation.totalDurationSeconds, 7200)
        XCTAssertEqual(presentation.primaryAction, .playAgain)
    }

    func testPositionAtTheEndCountsAsFinished() throws {
        let detail = try audiobook(
            title: "Book",
            extra: #""user_data":{"played":false,"position_seconds":14398},"#,
            audiobook: #""total_duration_seconds":14400"#
        )
        let presentation = BookDetailPresentation(detail: detail, isMarkedFinished: false)

        XCTAssertEqual(presentation.primaryAction, .playAgain)
    }

    // MARK: - Player handoff

    func testPlayerShowsTheSameCleanedTitleAndAuthorsAsTheDetailPage() throws {
        let detail = try audiobook(
            title: "Stormlight Archive 5 - Wind and Truth (5 of 5)",
            extra: #""versions":[{"file_id":1,"duration":3600,"codec_audio":"aac"}],"#,
            audiobook: #""series":{"name":"Stormlight Archive","entries":[]},"authors":[{"name":"Brandon Sanderson"},{"name":"Someone Else"}]"#
        )
        let presentation = BookDetailPresentation(detail: detail, isMarkedFinished: false)
        let context = try XCTUnwrap(AudiobookPlaybackContext(detail: detail))

        XCTAssertEqual(context.title, "Wind and Truth")
        XCTAssertEqual(context.title, presentation.title)
        XCTAssertEqual(context.subtitle, presentation.playerSubtitle)
    }

    // MARK: - Details facts

    func testAudiobookFactsReplaceFilmCredits() throws {
        let detail = try audiobook(
            title: "Book",
            extra: #""year":2021,"studios":["Should Not Appear"],"crew":[{"name":"Nobody","job":"Director"}],"versions":[{"file_id":1,"duration":3600,"codec_audio":"aac","container":"m4b"},{"file_id":2,"duration":3600,"codec_audio":"aac","container":"m4b"}],"#,
            audiobook: #""authors":[{"name":"Andy Weir"}],"narrators":[{"name":"Ray Porter, Someone Else"}],"publisher":"Audible Studios""#
        )

        let facts = DetailFacts(detail: detail).assembleFacts()

        XCTAssertEqual(facts.map(\.label), ["Author", "Narrators", "Publisher", "Released", "Length", "Format"])
        XCTAssertEqual(facts.map(\.value), [
            "Andy Weir",
            "Ray Porter & Someone Else",
            "Audible Studios",
            "2021",
            "2h",
            "AAC · M4B · 2 parts",
        ])
    }

    func testAudiobookFactsSkipMissingFields() throws {
        let facts = DetailFacts(detail: try audiobook(title: "Book")).assembleFacts()

        XCTAssertTrue(facts.isEmpty)
    }

    // MARK: - Fixtures

    private func audiobook(title: String, extra: String = "", audiobook: String = "") throws -> ItemDetail {
        let json = """
        {\(extra)"content_id":"book","type":"audiobook","title":"\(title)","audiobook":{\(audiobook)}}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ItemDetail.self, from: Data(json.utf8))
    }
}
