#if !os(macOS)
import Foundation
import XCTest
@testable import Silo

/// A request for a recap or its translation can cost the server's owner money.
/// These are the sequences in which none may be sent because the viewer chose
/// nothing, and the text that may not outlive the point or file it was for.
@MainActor
final class WatchCompanionSpendingTests: XCTestCase {
    private static let companion = "/api/v2/watch/episode:s1e4/companion"
    private static let recaps = "/api/v2/watch/episode:s1e4/companion/recaps"
    private static let earlier = "/api/v2/watch/episode:s1e4/companion/earlier"

    private static let missing = #"{"state":"not_started"}"#
    private static let preparing = #"{"state":"preparing"}"#
    private static let failed = #"{"state":"failed"}"#
    private static let empty = #"{"state":"empty"}"#

    /// So far without text, in the language the server means to write it in.
    private static func unwritten(_ state: String, _ language: String) -> String {
        #"{"state":"\#(state)","language":"\#(language)"}"#
    }

    private static let noSubtitles = #"{"state":"empty","reason":"no_subtitles","language":"en"}"#
    private static let spanishUntranslated = #"{"state":"ready","language":"es","up_to_seconds":750,"exact":true,"events":[{"text":"Hola."}],"translation":{"language":"en","state":"not_started"}}"#

    /// So far, stored up to a point, with its translation in some state.
    private static func stored(_ upTo: Int = 750, _ text: String = "Stored.", translation: String? = nil) -> String {
        let note = translation.map { #","translation":{"language":"de","state":"\#($0)"}"# } ?? ""
        return #"{"state":"ready","language":"en","up_to_seconds":\#(upTo),"exact":true,"events":[{"text":"\#(text)"}]\#(note)}"#
    }

    private static let untranslated = stored(translation: "not_started")

    /// A title page's read. Previously on is being written, so it is read again.
    private static func page(
        _ soFar: String?, at resume: Int = 766, file: Int = 48, previously: String = preparing, lastSeason: String = empty
    ) -> String {
        #"{"target":{"content_id":"episode:s1e4","file_id":"\#(file)","resume_seconds":\#(resume)},"#
            + #""previously":\#(previously),"last_season":\#(lastSeason)"# + (soFar.map { #","so_far":\#($0)"# } ?? "") + "}"
    }

    /// One server and one app.
    @MainActor
    private final class Bench {
        let stub = APIv2TestStub()
        let api: APIv2Client

        init(_ test: XCTestCase) async throws {
            let name = "WatchCompanionSpendingTests.\(UUID().uuidString)"
            let suite = try XCTUnwrap(UserDefaults(suiteName: name))
            test.addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
            let tokens = TokenStore(
                keychain: SharedKeychain(service: name, accessGroup: nil), defaults: SharedDefaults(suite: suite, standard: suite)
            )
            await tokens.switchActiveServer(serverId: "test-server")
            await tokens.setServerUrl("https://companion.example")
            await tokens.setProfileId("profile-one")
            let http = HTTPClient(session: stub.makeSession(), tokenStore: tokens)
            api = APIv2Client(http: http, tokenStore: tokens, isUpdateRequired: { false })
            stub.reply(path: WatchCompanionSpendingTests.recaps, 202, WatchCompanionSpendingTests.preparing)
        }

        /// Answers reads with these in turn, then with the last one.
        func reads(_ answers: [String]) {
            stub.sequence(path: WatchCompanionSpendingTests.companion, answers.dropLast().map { .json(200, $0) })
            stub.reply(path: WatchCompanionSpendingTests.companion, 200, answers.last ?? "")
        }

        func recap(file: Int? = 48) -> RecapModel {
            RecapModel(source: .titlePage(contentId: "episode:s1e4", fileId: file), api: api)
        }

        func count(_ path: String) -> Int { stub.requests.filter { $0.path == path }.count }

        /// Reads of the recap as written.
        var originalReads: Int { stub.requests.filter { $0.url?.query?.contains("original=true") == true }.count }

        /// How often `path` was read before the first request for a recap.
        func readsBeforeAsking(_ path: String) -> Int {
            stub.requests.prefix { $0.method != "POST" }.filter { $0.path == path }.count
        }

        /// How often `path` was read before the second request for a recap.
        func readsBeforeSecondRequest(_ path: String) -> Int {
            let second = stub.requests.indices.filter { stub.requests[$0].method == "POST" }.dropFirst().first
            return stub.requests.prefix(second ?? 0).filter { $0.path == path && $0.method != "POST" }.count
        }

        /// What each request asked for, in order.
        var asked: [[String: Any]] {
            stub.requests.filter { $0.method == "POST" }.map { request in
                request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            }
        }

        var kinds: [String] { asked.map { $0["kind"] as? String ?? "unreadable" } }
    }

    // MARK: Requests nobody chose

    @MainActor
    private struct Sequence {
        let name: String
        let reads: [String]
        var file: Int? = 48
        var asks: [String] = []
        var status: RecapModel.Status?
    }

    /// Only what the first read after opening finds missing is asked for, with
    /// its translation. What a later read finds waits for the viewer.
    func testOnlyWhatTheViewerOpenedIsAskedFor() async throws {
        let sequences: [Sequence] = [
            .init(name: "missing at first", reads: [Self.page(Self.missing), Self.page(Self.preparing)], asks: ["so_far"]),
            .init(name: "written while the viewer waits, then translated",
                  reads: [Self.page(Self.preparing), Self.page(Self.untranslated), Self.page(Self.stored(translation: "preparing"))],
                  asks: ["so_far"]),
            .init(name: "turns up later", reads: [Self.page(nil), Self.page(Self.missing)], status: .failed(canRetry: true)),
            .init(name: "turns up later, untranslated", reads: [Self.page(nil), Self.page(Self.untranslated)]),
            .init(name: "another client's writer went away", reads: [Self.page(Self.preparing), Self.page(Self.missing)],
                  status: .failed(canRetry: true)),
            .init(name: "its translation's writer went away",
                  reads: [Self.page(Self.stored(translation: "preparing")), Self.page(Self.untranslated)]),
            .init(name: "had failed", reads: [Self.page(Self.failed), Self.page(Self.missing)], status: .failed(canRetry: true)),
            .init(name: "had failed, untranslated", reads: [Self.page(Self.failed), Self.page(Self.untranslated)]),
            .init(name: "was stored a moment ago", reads: [Self.page(Self.stored()), Self.page(Self.missing)],
                  status: .failed(canRetry: true)),
            .init(name: "another point", reads: [Self.page(Self.preparing), Self.page(Self.untranslated, at: 900)]),
            .init(name: "a point it had left",
                  reads: [Self.page(Self.preparing), Self.page(Self.preparing, at: 300), Self.page(Self.untranslated)]),
            .init(name: "another file", reads: [Self.page(Self.preparing), Self.page(Self.untranslated, file: 49)], file: nil),
            .init(name: "a file it had left",
                  reads: [Self.page(Self.preparing), Self.page(Self.preparing, file: 49), Self.page(Self.untranslated)], file: nil),
        ]
        try await run(sequences)
    }

    /// A recap that turns to another language before it is written, because the
    /// server could not read the subtitles it meant to use, is asked for once
    /// more in the new one.
    func testARecapThatChangesLanguageIsAskedForOncePerLanguage() async throws {
        let missing = { Self.page(Self.unwritten("not_started", $0)) }
        let preparing = { Self.page(Self.unwritten("preparing", $0)) }
        try await run([
            .init(name: "asked for, then another language",
                  reads: [missing("en"), preparing("en"), missing("es"), preparing("es")],
                  asks: ["so_far", "so_far"], status: .writing),
            .init(name: "back to the first language",
                  reads: [missing("en"), missing("es"), missing("en")],
                  asks: ["so_far", "so_far"], status: .failed(canRetry: true)),
            .init(name: "a third language", reads: [missing("en"), missing("es"), missing("fr"), preparing("fr")],
                  asks: ["so_far", "so_far", "so_far"], status: .writing),
            .init(name: "being written when it opened", reads: [preparing("en"), missing("es"), preparing("es")],
                  asks: ["so_far"], status: .writing),
            .init(name: "the same language", reads: [missing("en"), preparing("en"), missing("en")],
                  asks: ["so_far"], status: .failed(canRetry: true)),
            .init(name: "a language that was not named", reads: [Self.page(Self.preparing), missing("es")],
                  status: .failed(canRetry: true)),
            .init(name: "failed in the first language",
                  reads: [Self.page(Self.unwritten("failed", "en")), missing("es"), preparing("es")],
                  asks: ["so_far"], status: .writing),
            .init(name: "the new one's translation",
                  reads: [missing("en"), missing("es"), Self.page(Self.spanishUntranslated),
                          Self.page(Self.stored(translation: "preparing"))],
                  asks: ["so_far", "so_far", "so_far"], status: .ready),
            .init(name: "another point", reads: [preparing("en"), Self.page(Self.unwritten("not_started", "es"), at: 300)],
                  status: .failed(canRetry: true)),
            .init(name: "written before the language changed",
                  reads: [Self.page(Self.stored()), missing("es")], status: .failed(canRetry: true)),
            .init(name: "nothing left to read", reads: [missing("en"), preparing("en"), Self.page(Self.noSubtitles)],
                  asks: ["so_far"], status: .noSubtitles),
            .init(name: "no subtitles from the start", reads: [Self.page(Self.noSubtitles)], status: .noSubtitles),
        ])
    }

    /// Leaving the app before a request went out keeps what was granted, and
    /// not for a language that was asked for.
    func testAGrantThatWasNotSentIsCheckedAgain() async throws {
        let bench = try await Bench(self)
        bench.reads(["en", "es", "en"].map { Self.page(Self.unwritten("not_started", $0)) })
        var reports = 0
        var waiting: CheckedContinuation<Void, Never>?
        let recap = RecapModel(
            source: .player(contentId: "episode:s1e4", fileId: 48, attemptId: "a"), api: bench.api,
            reportProgress: {
                reports += 1
                // The point, the first request, and the second.
                if reports == 3 { await withCheckedContinuation { waiting = $0 } }
                return 766
            }
        )
        recap.want([.soFar])
        try await waitUntil("the second report", timeout: .seconds(8)) { waiting != nil }
        recap.stop()
        waiting?.resume()
        recap.resume()
        try await waitUntil("Try again", timeout: .seconds(8)) { recap.status(.soFar) == .failed(canRetry: true) }
        XCTAssertEqual(bench.kinds, ["so_far"])
        recap.stop()
    }

    /// What the server asked to wait holds for the new language too, and what
    /// was not sent is not used up.
    func testABusyServerIsAskedForTheNewLanguageAfterItsWait() async throws {
        let bench = try await Bench(self)
        bench.reads(["en", "es"].map { Self.page(Self.unwritten("not_started", $0)) })
        bench.stub.sequence(path: Self.recaps, [
            .json(503, #"{"type":"x","title":"T","status":503,"detail":"d"}"#, headers: ["Retry-After": "5"]),
        ])
        let recap = bench.recap()
        let start = ContinuousClock.now
        recap.want([.previously, .soFar])
        try await waitUntil("the request", timeout: .seconds(30)) { bench.kinds == ["so_far", "so_far"] }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .seconds(5))
        XCTAssertEqual(recap.status(.soFar), .writing)
        recap.stop()
    }

    /// Closing and opening a recap again is another choice, but the server's
    /// wait stands.
    func testOpeningAgainKeepsTheWaitTheServerAskedFor() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(Self.missing)])
        bench.stub.sequence(path: Self.recaps, [
            .json(429, #"{"type":"x","title":"T","status":429,"detail":"d"}"#, headers: ["Retry-After": "5"]),
        ])
        let recap = bench.recap()
        let start = ContinuousClock.now
        recap.want([.previously, .soFar])
        try await waitUntil("the refusal") { recap.status(.soFar) == .failed(canRetry: false) }
        recap.want([.previously])
        recap.want([.previously, .soFar])
        try await waitUntil("the request", timeout: .seconds(30)) { bench.kinds == ["so_far", "so_far"] }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .seconds(5))
        recap.stop()
    }

    /// The wait holds for a translation as well.
    func testABusyServerIsAskedForATranslationAfterItsWait() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(Self.unwritten("not_started", "en")), Self.page(Self.spanishUntranslated)])
        bench.stub.sequence(path: Self.recaps, [
            .json(429, #"{"type":"x","title":"T","status":429,"detail":"d"}"#, headers: ["Retry-After": "5"]),
        ])
        let recap = bench.recap()
        let start = ContinuousClock.now
        recap.want([.previously, .soFar])
        try await waitUntil("the translation", timeout: .seconds(30)) { bench.kinds == ["so_far", "so_far"] }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .seconds(5))
        recap.stop()
    }

    /// A new language the original's read saw being written brings its translation.
    func testARecapTheOriginalsReadSawBeingWrittenIsTranslated() async throws {
        let bench = try await Bench(self)
        let translated = #"{"state":"ready","language":"es","bullets":[{"text":"One."}],"translation":{"language":"en","state":"ready"}}"#
        func page(_ soFar: String) -> String { Self.page(soFar, previously: translated) }
        let missing = page(Self.unwritten("not_started", "en"))
        bench.reads([missing, missing, page(Self.unwritten("preparing", "es")), page(Self.spanishUntranslated)])
        bench.stub.sequence(path: Self.recaps, [.json(422, #"{"type":"x","title":"T","status":422,"detail":"d"}"#)])
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        try await waitUntil("the refusal") { recap.status(.soFar) == .failed(canRetry: true) }
        recap.showOriginal(true)
        try await waitUntil("the original") { bench.originalReads == 1 && recap.translationNote(.previously) == .original }
        XCTAssertEqual(bench.kinds, ["so_far"])
        recap.showOriginal(false)
        try await waitUntil("the translation", timeout: .seconds(8)) { bench.kinds == ["so_far", "so_far"] }
        recap.stop()
    }

    /// Another client's recap in the new language is the viewer's too, with its
    /// translation.
    func testARecapAnotherClientWritesInTheNewLanguageIsFollowed() async throws {
        let bench = try await Bench(self)
        bench.reads([
            Self.page(Self.unwritten("not_started", "en")), Self.page(Self.unwritten("preparing", "es")),
            Self.page(Self.spanishUntranslated), Self.page(Self.stored(translation: "preparing")),
        ])
        bench.stub.sequence(path: Self.recaps, [.json(422, #"{"type":"x","title":"T","status":422,"detail":"d"}"#)])
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        try await waitUntil("the refusal") { recap.status(.soFar) == .failed(canRetry: true) }
        try await waitUntil("the other client's", timeout: .seconds(8)) { recap.status(.soFar) == .writing }
        XCTAssertEqual(bench.kinds, ["so_far"])
        try await waitUntil("its translation", timeout: .seconds(8)) { bench.kinds == ["so_far", "so_far"] }
        XCTAssertEqual(bench.readsBeforeSecondRequest(Self.companion), 3)
        recap.stop()
    }

    /// The wait after a failure is for the language that failed.
    func testAnOldWaitNeitherLocksNorUnlocksTryAgainForANewLanguage() async throws {
        func failed(_ language: String, _ seconds: Int) -> String {
            Self.page(#"{"state":"failed","language":"\#(language)","retry_after_seconds":\#(seconds)}"#)
        }
        let long = try await Bench(self), short = try await Bench(self), back = try await Bench(self)
        // Spanish fails for good, and it turns back to English, which was used.
        back.reads([Self.page(Self.unwritten("preparing", "en")), failed("es", 900), Self.page(Self.unwritten("not_started", "en"))])
        // English fails for good, and the Spanish writer is lost.
        long.reads([failed("en", 900)] + ["es", "es"].map { Self.page(Self.unwritten("not_started", $0)) })
        // English may be tried again soon, and Spanish not for long.
        short.reads([failed("en", 5), failed("es", 900)])
        let recaps = [long.recap(), short.recap(), back.recap()]
        for recap in recaps { recap.want([.previously, .soFar]) }
        try await waitUntil("Try again", timeout: .seconds(12)) { recaps[0].status(.soFar) == .failed(canRetry: true) }
        try await waitUntil("Try again for English", timeout: .seconds(12)) { recaps[2].status(.soFar) == .failed(canRetry: true) }
        XCTAssertEqual(back.kinds, [])
        try await waitUntil("three reads", timeout: .seconds(12)) { short.count(Self.companion) >= 3 }
        XCTAssertEqual(recaps[1].status(.soFar), .failed(canRetry: false))
        XCTAssertEqual(short.kinds, [])
        for recap in recaps { recap.stop() }
    }

    /// A refusal is for the language it was in.
    func testARefusalDoesNotCountForAnotherLanguage() async throws {
        let bench = try await Bench(self)
        bench.reads([
            Self.page(Self.unwritten("not_started", "en")), Self.page(Self.unwritten("not_started", "en")),
            Self.page(Self.unwritten("not_started", "es")), Self.page(Self.unwritten("preparing", "es")),
        ])
        bench.stub.sequence(path: Self.recaps, [.json(422, #"{"type":"x","title":"T","status":422,"detail":"d"}"#)])
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        try await waitUntil("the refusal") { recap.status(.soFar) == .failed(canRetry: true) }
        try await waitUntil("the new language", timeout: .seconds(20)) { bench.count(Self.companion) >= 4 }
        XCTAssertEqual(bench.kinds, ["so_far", "so_far"])
        try await waitUntil("the recap being written") { recap.status(.soFar) == .writing }
        recap.stop()
    }

    /// The answer to a request can already name the language the server turned to.
    func testTheLanguageAnAnswerNamesIsUsedUp() async throws {
        let bench = try await Bench(self)
        bench.stub.reply(path: Self.recaps, 202, Self.unwritten("preparing", "es"))
        bench.reads(["en", "es", "fr"].map { Self.page(Self.unwritten("not_started", $0)) })
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        try await waitUntil("a read after the third", timeout: .seconds(15)) { bench.count(Self.companion) >= 4 }
        // For English and French, and not for the Spanish the first was answered in.
        XCTAssertEqual(bench.kinds, ["so_far", "so_far"])
        XCTAssertEqual(bench.readsBeforeSecondRequest(Self.companion), 3)
        recap.stop()
    }

    /// An answer that needs no writing is what the viewer asked for, whichever
    /// call it comes to.
    func testAnAnswerEndsTheChoice() async throws {
        let turned = Self.page(Self.unwritten("not_started", "es"))
        for answer in [Self.stored(), Self.noSubtitles] {
            let toRequest = try await Bench(self), toOriginal = try await Bench(self)
            toRequest.stub.reply(path: Self.recaps, 200, answer)
            toRequest.reads([Self.page(Self.unwritten("not_started", "en")), turned])
            let waiting = Self.page(Self.unwritten("preparing", "en"))
            toOriginal.reads([waiting, waiting, Self.page(answer), turned])
            let recaps = [toRequest.recap(), toOriginal.recap()]
            for recap in recaps { recap.want([.previously, .soFar]) }
            try await waitUntil("the first read") { recaps[1].status(.soFar) == .writing }
            recaps[1].showOriginal(true)
            try await waitUntil("the reads after it", timeout: .seconds(20)) {
                toRequest.count(Self.companion) >= 3 && toOriginal.count(Self.companion) >= 5
            }
            XCTAssertGreaterThanOrEqual(toOriginal.originalReads, 1)
            XCTAssertEqual(toRequest.kinds, ["so_far"])
            XCTAssertEqual(toOriginal.kinds, [])
            for recap in recaps { recap.stop() }
        }
    }

    /// Recaps that were only read, as when the page never learned its file.
    func testARecapNobodyChoseIsNotAskedForInAnotherLanguage() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(Self.unwritten("preparing", "en")), Self.page(Self.unwritten("not_started", "es"))])
        let recap = bench.recap()
        recap.want([.previously, .soFar], mayAsk: false)
        try await waitUntil("two more reads", timeout: .seconds(12)) { bench.count(Self.companion) >= 3 }
        XCTAssertEqual(bench.kinds, [])
        recap.stop()
    }

    /// The original's read asks for nothing, and takes nothing away.
    func testTheOriginalsReadLeavesTheNewLanguageToTheNextRead() async throws {
        let bench = try await Bench(self)
        let waiting = Self.page(Self.unwritten("preparing", "en"))
        bench.reads([waiting, waiting, Self.page(Self.unwritten("not_started", "es"))])
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        try await waitUntil("the first read") { recap.status(.soFar) == .writing }
        recap.showOriginal(true)
        try await waitUntil("the request", timeout: .seconds(12)) { bench.kinds == ["so_far"] }
        let originals = bench.stub.requests.prefix { $0.method != "POST" }.map {
            $0.url?.query?.contains("original=true") == true
        }
        XCTAssertEqual(originals, [false, false, true, false])
        recap.stop()
    }

    /// A failure only the original's read saw uses its language up.
    func testALanguageTheOriginalsReadSawFailIsNotAskedForAgain() async throws {
        let bench = try await Bench(self)
        let waiting = Self.page(Self.unwritten("preparing", "en"))
        bench.reads([
            waiting, waiting, Self.page(Self.unwritten("failed", "es")), Self.page(Self.unwritten("not_started", "es")),
        ])
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        try await waitUntil("the first read") { recap.status(.soFar) == .writing }
        recap.showOriginal(true)
        try await waitUntil("a read after the original's", timeout: .seconds(12)) { bench.count(Self.companion) >= 4 }
        try await waitUntil("Try again") { recap.status(.soFar) == .failed(canRetry: true) }
        XCTAssertEqual(bench.kinds, [])
        recap.stop()
    }

    /// The list of episodes failing says nothing about the recap being written.
    func testARecapBeingWrittenIsWaitedForWhileTheEpisodesFail() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(Self.unwritten("preparing", "en"), previously: Self.covered)])
        bench.stub.reply(path: Self.earlier, .json(503, #"{"type":"x","title":"T","status":503,"detail":"d"}"#))
        let model = CatchMeUpModel(
            subject: .init(contentId: "episode:s1e4", fileId: 48, season: 1, episode: 4, code: "S01E04"), api: bench.api
        )
        model.open()
        try await waitUntil("six failures", timeout: .seconds(30)) { bench.count(Self.earlier) >= 6 }
        XCTAssertEqual(model.recap.status(.soFar), .writing)
        XCTAssertFalse(model.recap.isUnreachable)
        model.close()
    }

    /// The film can play on for minutes while the server reads its subtitles,
    /// and it takes no request for a position playback has left.
    func testANewLanguageIsAskedForWherePlaybackIsNow() async throws {
        let bench = try await Bench(self)
        bench.reads([
            Self.page(Self.unwritten("not_started", "en")), Self.page(Self.unwritten("not_started", "es")),
            Self.page(Self.unwritten("not_started", "es")), Self.page(Self.unwritten("preparing", "es")),
        ])
        var position = 766.0
        let recap = RecapModel(
            source: .player(contentId: "episode:s1e4", fileId: 48, attemptId: "a"), api: bench.api,
            reportProgress: { position }
        )
        recap.want([.soFar])
        try await waitUntil("the first request") { bench.kinds.count == 1 }
        position = 900
        try await waitUntil("the second request", timeout: .seconds(15)) { bench.kinds.count == 2 }
        XCTAssertEqual(bench.asked.map { $0["at_seconds"] as? Int }, [766, 900])
        let positions = bench.stub.requests.filter { $0.path == Self.companion }.map { request in
            URLComponents(string: request.url?.absoluteString ?? "")?.queryItems?.first { $0.name == "at" }?.value
        }
        XCTAssertEqual(positions.prefix(3), ["766", "766", "900"], "Not read at the new position before asking")
        try await waitUntil("a read after it", timeout: .seconds(6)) { bench.count(Self.companion) >= 4 }
        XCTAssertEqual(recap.status(.soFar), .writing)
        XCTAssertEqual(bench.kinds.count, 2)
        recap.stop()
    }

    private func run(_ sequences: [Sequence]) async throws {
        var running: [(Sequence, Bench, RecapModel)] = []
        for sequence in sequences {
            let bench = try await Bench(self)
            bench.reads(sequence.reads)
            let recap = bench.recap(file: sequence.file)
            recap.want([.previously, .soFar])
            running.append((sequence, bench, recap))
        }
        for (sequence, bench, recap) in running {
            // Previously on keeps being read, so one more read means that the
            // app is done with the answers before it.
            try await waitUntil("the reads: \(sequence.name)", timeout: .seconds(30)) {
                bench.count(Self.companion) > sequence.reads.count
            }
            XCTAssertEqual(bench.kinds, sequence.asks, sequence.name)
            if let status = sequence.status { XCTAssertEqual(recap.status(.soFar), status, sequence.name) }
            recap.stop()
        }
    }

    /// The server can take a request and answer that the recap failed.
    func testAFailedAnswerTakesTheTranslationsPermissionToo() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(Self.missing), Self.page(Self.untranslated)])
        bench.stub.reply(path: Self.recaps, 200, Self.failed)
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        try await waitUntil("two more reads", timeout: .seconds(12)) { bench.count(Self.companion) >= 3 }
        XCTAssertEqual(bench.kinds, ["so_far"])
        recap.stop()
    }

    func testAFailureOnlyTheOriginalsReadSawCounts() async throws {
        let bench = try await Bench(self)
        let waiting = Self.page(Self.preparing)
        bench.reads([waiting, waiting, Self.page(Self.failed), Self.page(Self.untranslated)])
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        try await waitUntil("the first read") { recap.status(.soFar) == .writing }
        recap.showOriginal(true)
        try await waitUntil("two reads after the original's", timeout: .seconds(12)) { bench.count(Self.companion) >= 5 }
        XCTAssertGreaterThanOrEqual(bench.originalReads, 1)
        XCTAssertEqual(bench.kinds, [])
        recap.stop()
    }

    /// It counts even when the rest of that read can't be used.
    func testAFailureInAnOriginalOfAnotherPointCounts() async throws {
        let bench = try await Bench(self)
        let waiting = Self.page(Self.stored(translation: "ready"))
        let covered = #"{"state":"ready","language":"en","bullets":[{"text":"One."}],"translation":{"language":"de","state":"not_started"}}"#
        bench.reads([
            waiting, waiting, Self.page(Self.stored(900), at: 910, previously: Self.failed),
            Self.page(Self.stored(900, translation: "preparing"), at: 910, previously: covered),
        ])
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        try await waitUntil("the recap") { !recap.sentences(.soFar).isEmpty }
        recap.showOriginal(true)
        try await waitUntil("two reads after the original's", timeout: .seconds(12)) { bench.count(Self.companion) >= 5 }
        XCTAssertEqual(bench.originalReads, 1)
        XCTAssertEqual(bench.kinds, [])
        recap.stop()
    }

    /// Opening Last season gives a permission for Last season alone.
    func testAFailureIsNotAskedForAgainWhenLastSeasonOpens() async throws {
        let refused = try await Bench(self)
        refused.reads([Self.page(Self.missing), Self.page(Self.untranslated, lastSeason: Self.missing)])
        refused.stub.reply(path: Self.recaps, 500, #"{"type":"x","title":"T","status":500,"detail":"d"}"#)
        let afterRequest = refused.recap()
        afterRequest.want([.previously, .soFar])

        let unreachable = try await Bench(self)
        unreachable.stub.reply(path: Self.companion, .failure(URLError(.networkConnectionLost)))
        let afterReads = unreachable.recap()
        afterReads.want([.previously, .soFar])

        try await waitUntil("the refusal") { refused.kinds == ["so_far"] }
        try await waitUntil("reading to fail", timeout: .seconds(20)) { afterReads.isUnreachable }
        unreachable.reads([Self.page(Self.missing, lastSeason: Self.missing)])
        for recap in [afterRequest, afterReads] { recap.want([.previously, .soFar, .lastSeason]) }

        try await waitUntil("Last season", timeout: .seconds(8)) {
            refused.kinds.contains("last_season") && unreachable.kinds.contains("last_season")
        }
        XCTAssertEqual(refused.kinds, ["so_far", "last_season"])
        XCTAssertEqual(unreachable.kinds, ["last_season"])
        for recap in [afterRequest, afterReads] { recap.stop() }
    }

    func testTheOriginalsReadAsksForNothingAndItsPointCounts() async throws {
        let bench = try await Bench(self)
        let stored = Self.page(Self.stored(translation: "ready"), previously: Self.empty)
        bench.reads([stored, stored, Self.page(Self.missing, at: 300, previously: Self.empty)])
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        try await waitUntil("the recap") { !recap.sentences(.soFar).isEmpty }
        recap.setReading(.soFar, true)

        recap.showOriginal(true)

        try await waitUntil("a usual read after the original's", timeout: .seconds(8)) { bench.count(Self.companion) >= 4 }
        XCTAssertEqual(bench.originalReads, 1)
        try await waitUntil("the new point's status") { recap.status(.soFar) == .failed(canRetry: true) }
        XCTAssertTrue(recap.sentences(.soFar).isEmpty, "Text from past the point stayed")
        XCTAssertFalse(recap.showsOriginal)
        XCTAssertEqual(bench.kinds, [])
        recap.stop()
    }

    func testTryAgainAsksOnlyOnAReadSentAfterIt() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(Self.failed), Self.page(Self.missing)])
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        try await waitUntil("the failure") { recap.status(.soFar) == .failed(canRetry: true) }
        bench.stub.hold(path: Self.companion)
        await bench.stub.waitUntilHeld()

        recap.retry(.soFar)
        bench.stub.release()

        try await waitUntil("the request") { bench.kinds == ["so_far"] }
        XCTAssertEqual(bench.readsBeforeAsking(Self.companion), 3)
        recap.stop()
    }

    func testClosingWhileAnAnswerIsOnItsWayAsksForNothing() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(Self.missing)])
        bench.stub.hold(path: Self.companion)
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        await bench.stub.waitUntilHeld()
        recap.stop()
        bench.stub.release()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(bench.kinds, [])
    }

    /// Playback went on before the request could be sent.
    func testAPointPlaybackHasLeftIsNotAskedFor() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(Self.missing)])
        var reports = [766.0, 900, 900, 900]
        let recap = RecapModel(
            source: .player(contentId: "episode:s1e4", fileId: 48, attemptId: "a"), api: bench.api,
            reportProgress: { reports.count > 1 ? reports.removeFirst() : reports.first }
        )
        recap.want([.soFar])
        try await waitUntil("Try again", timeout: .seconds(6)) { recap.status(.soFar) == .failed(canRetry: true) }
        XCTAssertEqual(recap.point, 900)
        XCTAssertEqual(bench.kinds, [])
        recap.retry(.soFar)
        try await waitUntil("the viewer's request") { bench.kinds == ["so_far"] }
        recap.stop()
    }

    /// Moving back before the first answer changes the point, not the choice.
    func testMovingBackBeforeTheFirstAnswerKeepsTheRequest() async throws {
        let bench = try await Bench(self)
        bench.stub.reply(path: Self.companion, 200, Self.page(nil))
        var position = 766.0
        let player = PlayerCompanionModel(
            api: bench.api, moment: { .init(position: position, isPaused: true) }, reportProgress: { position }
        )
        player.playbackChanged(
            to: .init(contentId: "episode:s1e4", fileId: 48, attemptId: "a", isMovie: false),
            capability: .init(justSaid: true, recaps: true)
        )
        try await waitUntil("the library's answer") { player.offer != .none }
        bench.reads([Self.page(Self.missing)])
        bench.stub.hold(path: Self.companion)
        player.open()
        await bench.stub.waitUntilHeld()

        position = 600
        player.positionChanged(to: position)
        bench.stub.release()

        XCTAssertTrue(player.isOpen)
        try await waitUntil("the request") { !bench.kinds.isEmpty }
        XCTAssertEqual(bench.asked.first?["at_seconds"] as? Int, 600)
        player.close()
    }

    func testARequestNamesTheFileThatWasRead() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(Self.missing)])
        let recap = bench.recap(file: nil)
        recap.want([.soFar])
        try await waitUntil("the request") { bench.kinds == ["so_far"] }
        XCTAssertEqual(bench.asked.first?["file_id"] as? String, "48")
        // The server takes the resume point, and refuses a request that names one.
        XCTAssertNil(bench.asked.first?["at_seconds"])
        recap.stop()
    }

    // MARK: Episodes

    private static let covered = #"{"state":"ready","bullets":[{"text":"One.","episode":{"id":"e1","season":1,"number":1}},{"text":"Two.","episode":{"id":"e2","season":1,"number":2}}]}"#

    private static func episodes(_ first: String, _ second: String) -> String {
        func item(_ number: Int, _ state: String) -> String {
            #"{"episode":{"id":"e\#(number)","season":1,"number":\#(number)},"events":[{"text":"E."}],"translation":{"language":"de","state":"\#(state)"}}"#
        }
        return #"{"items":[\#(item(1, first)),\#(item(2, second))],"page":{"has_more":false}}"#
    }

    private func catchMeUp(_ bench: Bench) -> CatchMeUpModel {
        bench.reads([Self.page(Self.stored(), previously: Self.covered)])
        return CatchMeUpModel(
            subject: .init(contentId: "episode:s1e4", fileId: 48, season: 1, episode: 4, code: "S01E04"), api: bench.api
        )
    }

    func testAnEpisodeIsAskedForOnlyOnAReadSentAfterItOpened() async throws {
        let bench = try await Bench(self)
        let model = catchMeUp(bench)
        bench.stub.reply(path: Self.earlier, 200, Self.episodes("not_started", "not_started"))
        bench.stub.hold(path: Self.earlier)
        model.open()
        await bench.stub.waitUntilHeld()
        model.openStop("e1")
        model.openStop("e2")
        bench.stub.release()

        try await waitUntil("the request") { !bench.kinds.isEmpty }
        XCTAssertGreaterThanOrEqual(bench.readsBeforeAsking(Self.earlier), 2)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(bench.asked.compactMap { $0["episode_id"] as? String }, ["e2"])
        model.close()
    }

    func testAnEpisodeWhoseWriterWentAwayIsAskedForWhenItOpensAgain() async throws {
        let bench = try await Bench(self)
        let model = catchMeUp(bench)
        bench.stub.sequence(path: Self.earlier, Array(repeating: .json(200, Self.episodes("preparing", "ready")), count: 2))
        bench.stub.reply(path: Self.earlier, 200, Self.episodes("not_started", "ready"))
        model.open()
        try await waitUntil("the episodes") { !model.episodes.isEmpty }
        model.openStop("e1")
        try await waitUntil("the lost writer", timeout: .seconds(6)) { model.openStop.flatMap(model.translationState) == .failed }
        XCTAssertEqual(bench.kinds, [])
        model.openStop(nil)
        model.openStop("e1")
        try await waitUntil("the viewer's request") { bench.kinds == ["episode"] }
        model.close()
    }

    /// A translation that comes while the viewer checks a line of the episode
    /// waits, as a recap's does.
    func testAnOpenedEpisodeKeepsItsTextWhileItIsRead() async throws {
        let bench = try await Bench(self)
        let model = catchMeUp(bench)
        bench.stub.reply(path: Self.earlier, 200, Self.episodes("preparing", "ready"))
        model.open()
        try await waitUntil("the episodes") { !model.episodes.isEmpty }
        model.openStop("e1")
        model.setReading("e1")
        let translated = Self.episodes("ready", "ready").replacingOccurrences(of: #""text":"E.""#, with: #""text":"Ü.""#)
        bench.stub.reply(path: Self.earlier, 200, translated)
        try await waitUntil("the translation", timeout: .seconds(8)) { model.openStop.map(model.holdsBackText) == true }
        XCTAssertEqual(model.openStop?.sentences.map(\.text), ["E."])
        // Closed and opened again without leaving it, as on Apple TV.
        model.openStop(nil)
        model.setReading("e1")
        model.openStop("e1")
        XCTAssertEqual(model.openStop?.sentences.map(\.text), ["Ü."])
        model.close()
    }

    func testAFailedEpisodeIsReadAgainWhenItOpens() async throws {
        let bench = try await Bench(self)
        let model = catchMeUp(bench)
        bench.stub.sequence(path: Self.earlier, [.json(200, Self.episodes("failed", "ready"))])
        bench.stub.reply(path: Self.earlier, 200, Self.episodes("not_started", "ready"))
        model.open()
        try await waitUntil("the episodes") { !model.episodes.isEmpty }
        model.openStop("e1")
        try await waitUntil("the viewer's request") { bench.kinds == ["episode"] }
        XCTAssertEqual(bench.readsBeforeAsking(Self.earlier), 2)
        model.close()
    }

    /// A card's menu can open before the page knows which file Play starts.
    private func early(_ bench: Bench) -> CatchMeUpModel {
        var subject = CatchMeUpSubject(contentId: "episode:s1e4", season: 1, episode: 4, code: "S01E04")
        subject.isFileSettled = false
        return CatchMeUpModel(subject: subject, api: bench.api)
    }

    func testAnEarlyOpeningStartsOnceThePageKnowsTheFile() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(Self.missing, file: 49, previously: Self.missing)])
        let model = early(bench)
        model.open()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(bench.stub.requests.count, 0)
        XCTAssertEqual(model.previouslyStatus, .loading)

        // Nothing is sent while the app is away.
        model.suspend()
        model.playSettled(on: .init(contentId: "episode:s1e4", fileId: 49))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(bench.stub.requests.count, 0)
        model.resume()

        try await waitUntil("both requests") { bench.kinds.count == 2 }
        XCTAssertEqual(Set(bench.kinds), ["so_far", "previously"])
        XCTAssertEqual(bench.asked.map { $0["file_id"] as? String }, ["49", "49"])
        model.close()
    }

    /// Opened too early and turned off meanwhile, it is not asked for when the
    /// page learns the file after the feature came back.
    func testTurnedOffBeforeTheFileIsKnownAsksForNothingLater() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(Self.missing, previously: Self.missing)])
        let model = CatchMeUpModel(
            subject: .init(contentId: "episode:s1e4", season: 1, episode: 4, isFileSettled: false), api: bench.api
        )
        model.open()
        model.turnOff()
        XCTAssertEqual(model.previouslyStatus, .off)
        model.playSettled(on: .init(contentId: "episode:s1e4", fileId: 48))
        model.suspend()
        model.resume()
        try await waitUntil("a read") { bench.count(Self.companion) > 0 }
        try await waitUntil("Try again") { model.previouslyStatus == .failed(canRetry: true) }
        XCTAssertTrue(bench.kinds.isEmpty)
        model.close()
    }

    /// When the page takes too long, only Try again asks, and for one file.
    func testAFileThePageNeverLearnsIsNotAskedForByItself() async throws {
        let bench = try await Bench(self)
        bench.stub.reply(path: Self.earlier, 200, Self.episodes("not_started", "ready"))
        bench.reads([Self.page(Self.missing, previously: Self.covered, lastSeason: Self.missing)])
        let model = early(bench)
        model.fileWaitLimit = .milliseconds(100)
        model.open()
        try await waitUntil("Try again") { model.recap.status(.soFar) == .failed(canRetry: true) && !model.episodes.isEmpty }
        model.openStop(CatchMeUpModel.lastSeasonId)
        try await waitUntil("Last season") { model.recap.status(.lastSeason) == .failed(canRetry: true) }
        model.openStop("e1")
        XCTAssertEqual(model.openStop.flatMap(model.translationState), .failed)
        let reads = bench.count(Self.companion)
        model.openStop(nil)
        try await waitUntil("the last read") { bench.count(Self.companion) > reads }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(bench.kinds, [])

        // The page learns another file before Try again's read answers.
        bench.stub.hold(path: Self.companion)
        model.recap.retry(.soFar)
        await bench.stub.waitUntilHeld()
        bench.reads([Self.page(Self.missing, file: 49, previously: Self.empty)])
        model.playSettled(on: .init(contentId: "episode:s1e4", fileId: 49))
        bench.stub.release()
        try await waitUntil("the page's file") { model.recap.target?.fileId == "49" }
        try await waitUntil("its answer") { model.recap.status(.soFar) == .failed(canRetry: true) }
        XCTAssertEqual(bench.kinds, [])

        model.recap.retry(.soFar)
        try await waitUntil("the viewer's request") { bench.kinds == ["so_far"] }
        XCTAssertEqual(bench.asked.first?["file_id"] as? String, "49")
        model.close()
    }

    // MARK: Requests the viewer chose

    /// Cutting off a request that is on its way would lose it for good.
    func testOpeningLastSeasonLosesNoRequestOnItsWay() async throws {
        let bench = try await Bench(self)
        bench.reads([
            Self.page(nil, previously: Self.missing, lastSeason: Self.missing),
            Self.page(nil, previously: Self.preparing, lastSeason: Self.missing),
        ])
        let recap = bench.recap()
        bench.stub.hold(path: Self.recaps)
        recap.want([.previously])
        await bench.stub.waitUntilHeld()

        recap.want([.previously, .lastSeason])
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(bench.count(Self.companion), 1, "The request was cut off")
        bench.stub.release()

        try await waitUntil("Last season") { bench.kinds == ["previously", "last_season"] }
        XCTAssertEqual(recap.status(.previously), .writing)
        recap.stop()
    }

    // MARK: Text that must not stay

    func testSupersededTextClearsAfterReadingAndRetryRequiresANewRead() async throws {
        for (answer, state) in [(Self.missing, WatchRecapState.notStarted), (Self.failed, .failed)] {
            let bench = try await Bench(self)
            bench.reads([
                Self.page(Self.stored(), previously: Self.empty),
                Self.page(answer, previously: Self.empty),
            ])
            let recap = bench.recap()
            defer { recap.stop() }
            recap.want([.soFar])
            try await waitUntil("the stored recap") { recap.status(.soFar) == .ready }
            recap.setReading(.soFar, true)
            recap.refresh()
            try await waitUntil("the replacement") { recap.sections[.soFar]?.state == state }
            XCTAssertEqual(recap.sentences(.soFar).map(\.text), ["Stored."])
            XCTAssertEqual(recap.status(.soFar), .ready)

            recap.setReading(.soFar, false)
            XCTAssertTrue(recap.sentences(.soFar).isEmpty)
            XCTAssertEqual(recap.status(.soFar), .failed(canRetry: true))
            XCTAssertTrue(bench.kinds.isEmpty)
            recap.retry(.soFar)
            try await waitUntil("the viewer's request") { bench.kinds == ["so_far"] }
            XCTAssertEqual(bench.readsBeforeAsking(Self.companion), 3)
        }
    }

    func testFailedRefreshKeepsOnlyTheFallbackSentByTheServer() async throws {
        let bench = try await Bench(self)
        let fallback = #"{"state":"failed","exact":false,"up_to_seconds":690,"events":[{"text":"Earlier."}]}"#
        bench.reads([
            Self.page(Self.stored(), previously: Self.empty),
            Self.page(fallback, previously: Self.empty),
        ])
        let recap = bench.recap()
        defer { recap.stop() }
        recap.want([.soFar])
        try await waitUntil("the stored recap") { recap.status(.soFar) == .ready }
        recap.refresh()
        try await waitUntil("the fallback") { recap.sections[.soFar]?.state == .failed }
        XCTAssertEqual(recap.sentences(.soFar).map(\.text), ["Earlier."])
        XCTAssertEqual(recap.status(.soFar), .ready)
        XCTAssertTrue(recap.newerSoFarFailed)
        XCTAssertTrue(bench.kinds.isEmpty)
    }

    /// A closed Last season says it is ready without its text. Opened while the
    /// server is away, it must not wait for that text for ever.
    func testLastSeasonWhoseTextNeverComesOffersTryAgain() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(nil, previously: Self.empty, lastSeason: #"{"state":"ready","language":"en"}"#)])
        let recap = bench.recap()
        defer { recap.stop() }
        recap.want([.previously])
        try await waitUntil("the closed season") { recap.sections[.lastSeason]?.state == .ready }
        bench.stub.reply(path: Self.companion, .failure(URLError(.networkConnectionLost)))
        recap.want([.previously, .lastSeason])
        try await waitUntil("Try again", timeout: .seconds(20)) { recap.status(.lastSeason) == .failed(canRetry: true) }
        XCTAssertTrue(bench.kinds.isEmpty)
    }

    func testClosedLastSeasonMayOmitStoredTextButAnOpenFailureClearsIt() async throws {
        let bench = try await Bench(self)
        bench.reads([
            Self.page(nil, previously: Self.empty, lastSeason: Self.covered),
            Self.page(nil, previously: Self.empty, lastSeason: #"{"state":"ready"}"#),
            Self.page(nil, previously: Self.empty, lastSeason: Self.failed),
        ])
        let recap = bench.recap()
        defer { recap.stop() }
        recap.want([.previously, .lastSeason])
        try await waitUntil("the season") { recap.status(.lastSeason) == .ready }
        recap.want([.previously])
        try await waitUntil("the closed season") { recap.sections[.lastSeason]?.sentences.isEmpty == true }
        XCTAssertEqual(recap.sentences(.lastSeason).count, 2)
        recap.want([.previously, .lastSeason])
        try await waitUntil("the failure") { recap.sections[.lastSeason]?.state == .failed }
        XCTAssertTrue(recap.sentences(.lastSeason).isEmpty)
        XCTAssertEqual(recap.status(.lastSeason), .failed(canRetry: true))
        XCTAssertTrue(bench.kinds.isEmpty)
    }

    func testTextPastThePointOrOfAnotherFileGoesEvenWhileItIsRead() async throws {
        let first = Self.page(Self.stored(), previously: Self.preparing)
        let movedBack = try await Bench(self), otherFile = try await Bench(self)
        movedBack.reads([first, Self.page(Self.missing, at: 300)])
        otherFile.reads([first, Self.page(Self.missing, file: 49)])
        let recaps = [movedBack.recap(file: nil), otherFile.recap(file: nil)]
        for recap in recaps {
            recap.want([.previously, .soFar])
            try await waitUntil("the recap") { !recap.sentences(.soFar).isEmpty }
            recap.setReading(.soFar, true)
        }
        try await waitUntil("the next reads", timeout: .seconds(6)) {
            movedBack.count(Self.companion) == 2 && otherFile.count(Self.companion) == 2
        }
        for recap in recaps {
            try await waitUntil("the text to go") { recap.sentences(.soFar).isEmpty }
            recap.stop()
        }
    }

    func testTheOriginalIsReadAgainWhenTheRecapChanged() async throws {
        let bench = try await Bench(self)
        let old = Self.page(Self.stored(750, "Alt.", translation: "ready"))
        let new = Self.page(Self.stored(900, "Neu.", translation: "ready"), at: 910)
        bench.reads([old, old, Self.page(Self.stored(750, "Old.")), new, Self.page(Self.stored(900, "New."), at: 910)])
        let recap = bench.recap()
        recap.want([.previously, .soFar])
        try await waitUntil("the translation") { recap.sentences(.soFar).first?.text == "Alt." }
        recap.showOriginal(true)
        try await waitUntil("the original") { recap.sentences(.soFar).first?.text == "Old." }
        XCTAssertEqual(bench.originalReads, 1)
        try await waitUntil("the newer original", timeout: .seconds(6)) { recap.sentences(.soFar).first?.text == "New." }
        XCTAssertEqual(bench.originalReads, 2)
        recap.stop()
    }

    func testAMovieOpensWithNothingEarlier() async throws {
        let bench = try await Bench(self)
        bench.reads([Self.page(Self.stored(), previously: Self.empty)])
        let model = CatchMeUpModel(subject: .init(contentId: "episode:s1e4", fileId: 48, title: "The Kestrel"), api: bench.api)
        model.open()
        try await waitUntil("the recap") { model.hasText }
        XCTAssertEqual(model.stops.map(\.kind), [.current])
        model.openStop(CatchMeUpModel.currentId)
        XCTAssertEqual(model.openStop?.sentences.map(\.text), ["Stored."])
        XCTAssertNil(model.previouslyStatus)
        XCTAssertEqual(bench.count(Self.earlier), 0)
        XCTAssertEqual(bench.kinds, [])
        model.close()
    }
}
#endif
