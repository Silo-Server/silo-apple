import XCTest
@testable import Silo

/// The guide is read a page of channels at a time, and a dense channel cuts
/// a page short in time. Joining the passes wrongly leaves a row with a hole
/// or the same hour twice, which no decoder test would notice.
@MainActor
final class LiveTVGuideLoaderTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_767_376_800) // 2026-01-02T18:00:00Z
    private let hour: TimeInterval = 3600

    private var request: LiveTVGuideRequest {
        LiveTVGuideRequest(start: start, end: start.addingTimeInterval(6 * hour))
    }

    private func at(_ hours: Double) -> Date { start.addingTimeInterval(hours * hour) }

    private func channel(_ id: String) -> LiveTVChannel {
        LiveTVChannel(id: id, name: "Channel \(id)")
    }

    private func program(_ channelId: String, _ from: Double, _ to: Double, id: String? = nil) -> LiveTVGuideCell {
        LiveTVGuideCell(
            startAt: at(from), endAt: at(to), status: "program",
            program: LiveTVProgram(
                id: id ?? "\(channelId)@\(from)", channelId: channelId,
                startAt: at(from), endAt: at(to), title: "On \(channelId)"
            )
        )
    }

    private func unavailable(_ from: Double, _ to: Double) -> LiveTVGuideCell {
        LiveTVGuideCell(startAt: at(from), endAt: at(to), status: "unavailable")
    }

    private func page(
        _ query: LiveTVGuideQuery,
        _ rows: [(String, [LiveTVGuideCell])],
        end: Date? = nil,
        nextCursor: String? = nil,
        revision: String = "rev-1"
    ) -> LiveTVGuidePage {
        LiveTVGuidePage(
            items: rows.map { LiveTVGuideRow(channel: channel($0.0), cells: $0.1) },
            page: LiveTVPageInfo(hasMore: nextCursor != nil, nextCursor: nextCursor),
            lineupRevision: revision,
            start: query.start,
            end: end ?? query.end,
            serverTime: start.addingTimeInterval(600),
            timezone: "Europe/Berlin"
        )
    }

    private func spans(_ window: LiveTVGuideWindow, _ channelId: String) -> [[Double]] {
        (window.row(for: channelId)?.blocks ?? []).map {
            [$0.start.timeIntervalSince(start) / hour, $0.end.timeIntervalSince(start) / hour]
        }
    }

    func testFollowsTheCursorThroughEveryPageOfChannels() async throws {
        var cursors: [String?] = []
        let guide = try await LiveTVGuideLoader.load(request) { query in
            cursors.append(query.cursor)
            return query.cursor == nil
                ? self.page(query, [("a", [self.program("a", 0, 6)])], nextCursor: "c1")
                : self.page(query, [("b", [self.program("b", 0, 6)])])
        }

        XCTAssertEqual(guide.rows.map(\.channel.id), ["a", "b"])
        XCTAssertEqual(cursors, [nil, "c1"])
        XCTAssertEqual(guide.timezone, "Europe/Berlin")
    }

    func testStartsAgainFromTheFirstPageWhenTheLineupChangedUnderItsCursor() async throws {
        var cursors: [String?] = []
        var lineupChanged = false
        let guide = try await LiveTVGuideLoader.load(request) { query in
            cursors.append(query.cursor)
            if query.cursor == "stale" {
                lineupChanged = true
                throw LiveTVFixtures.problem("invalid_cursor", status: 400)
            }
            if !lineupChanged {
                return self.page(query, [("a", [self.program("a", 0, 6)])], nextCursor: "stale")
            }
            return self.page(
                query, [("a", [self.program("a", 0, 6)]), ("c", [self.program("c", 0, 6)])], revision: "rev-2"
            )
        }

        XCTAssertEqual(guide.rows.map(\.channel.id), ["a", "c"])
        XCTAssertEqual(guide.lineupRevision, "rev-2")
        // First page, the refused cursor, then the first page again.
        XCTAssertEqual(cursors, [nil, "stale", nil])
    }

    func testGivesUpOnACursorThatKeepsBeingRefused() async {
        var reads = 0
        do {
            _ = try await LiveTVGuideLoader.load(request) { query in
                reads += 1
                if query.cursor != nil { throw LiveTVFixtures.problem("invalid_cursor", status: 400) }
                return self.page(query, [("a", [])], nextCursor: "stale")
            }
            XCTFail("the read should have failed")
        } catch {
            XCTAssertEqual(LiveTVRefusal(error), .invalidCursor)
        }
        // The first read and its restarts, two requests each.
        XCTAssertEqual(reads, 2 * (LiveTVGuideLoader.maxCursorRestarts + 1))
    }

    func testALineupAtTheServersCeilingIsReadWholeOnePageAChannel() async throws {
        // 500 channels so dense that a page holds one of them.
        let guide = try await LiveTVGuideLoader.load(request) { query in
            let index = query.cursor.flatMap(Int.init) ?? 0
            let id = "c\(index)"
            return self.page(query, [(id, [self.program(id, 0, 6)])], nextCursor: index < 499 ? String(index + 1) : nil)
        }

        XCTAssertEqual(guide.rows.count, 500)
        XCTAssertEqual(guide.rows.last?.channel.id, "c499")
    }

    func testAServerThatRepeatsACursorFailsTheReadInsteadOfShowingPartOfTheLineup() async {
        var reads = 0
        do {
            _ = try await LiveTVGuideLoader.load(request) { query in
                reads += 1
                return self.page(query, [("c\(reads)", [self.program("c\(reads)", 0, 6)])], nextCursor: "again")
            }
            XCTFail("a guide with channels missing must not load as if it were whole")
        } catch {
            XCTAssertEqual(error as? LiveTVGuideLoader.ReadError, .pagingDidNotEnd)
        }
        XCTAssertEqual(reads, 2)
    }

    func testAChangedRevisionBetweenTimePassesRestartsTheWholeGuide() async throws {
        for lineupChanges in [true, false] {
            var reads = 0
            let guide = try await LiveTVGuideLoader.load(request) { query in
                reads += 1
                if reads == 1 { return self.page(query, [("old", [])], end: self.at(2)) }
                var page = self.page(query, [("new", [])], revision: lineupChanges ? "rev-2" : "rev-1")
                // The search now finds other programs in the same lineup.
                if !lineupChanges { page.searchRevision = "search-2" }
                return page
            }
            XCTAssertEqual(reads, 3)
            XCTAssertEqual(guide.rows.map(\.id), ["new"])
            XCTAssertEqual(guide.lineupRevision, lineupChanges ? "rev-2" : "rev-1")
        }
    }

    func testAClippedLongProgramDoesNotJoinAGroupOfClips() {
        let long = LiveTVGuideBlock(channelId: "a", start: start, end: at(0.02), program: program("a", -1, 0.02).program)
        let clip = LiveTVGuideBlock(channelId: "a", cell: program("a", 0.02, 0.03))
        let row = LiveTVGuideChannelRow(channel: channel("a"), blocks: [long, clip])
        XCTAssertEqual(row.gridBlocks(shorterThan: 300), [long, clip])
    }

    func testGuideClockKeepsTheListingTimeWithNoDeviceRegion() throws {
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-16T23:15:00Z"))
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        for identifier in ["en", "", "en_US", "de_DE", "ar_SA"] {
            let text = LiveTVTimeZone.clock(start, in: zone, locale: Locale(identifier: identifier))
            let digits = text.compactMap(\.wholeNumberValue)
            XCTAssertTrue([[6, 1, 5], [0, 6, 1, 5], [1, 8, 1, 5]].contains(digits), identifier)
        }
    }

    func testGuideZoneLabelFollowsTheListingAcrossAClockChange() throws {
        let london = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        let device = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let before = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-03-29T00:45:00Z"))
        let after = before.addingTimeInterval(1800)
        XCTAssertNil(LiveTVTimeZone.label(for: device, at: before, device: device))
        XCTAssertEqual(LiveTVTimeZone.label(for: london, at: before, device: device), "UTC")
        let summer = try XCTUnwrap(LiveTVTimeZone.label(for: london, at: after, device: device))
        XCTAssertNotEqual(summer, "UTC")
    }

    func testRepeatedHourHasDistinctAbbreviationsEvenOnALocalGuide() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-01T05:15:00Z"))
        let end = start.addingTimeInterval(3600)
        XCTAssertNil(LiveTVTimeZone.label(for: zone, at: start, device: zone))
        XCTAssertNotEqual(LiveTVTimeZone.abbreviation(for: zone, at: start),
                          LiveTVTimeZone.abbreviation(for: zone, at: end))
    }

    func testReadsTheRestOfAWindowTheServerCutShortAndJoinsItRowByRow() async throws {
        var starts: [Date] = []
        let guide = try await LiveTVGuideLoader.load(request) { query in
            starts.append(query.start)
            if query.start == self.start, query.cursor == nil {
                // A full-length row, then the page ends: the next channel is too dense.
                return self.page(query, [("a", [self.program("a", 0, 6)])], nextCursor: "dense")
            }
            if query.start == self.start {
                // The dense channel alone, cut at two hours; `end` says so.
                return self.page(
                    query, [("dense", [self.program("dense", 0, 1), self.program("dense", 1, 2)])], end: self.at(2)
                )
            }
            // The remainder, asked for from the reported end.
            return self.page(query, [("a", [self.program("a", 2, 6)]), ("dense", [self.program("dense", 2, 6)])])
        }

        XCTAssertEqual(starts.last, at(2))
        // The row that already reached the end is not given the same time twice.
        XCTAssertEqual(spans(guide, "a"), [[0, 6]])
        XCTAssertEqual(spans(guide, "dense"), [[0, 1], [1, 2], [2, 6]])
    }

    func testLeavesNoHoleWhenTwoDenseChannelsAreCutAtDifferentTimes() async throws {
        // One program on each channel runs across both cuts; the server
        // reports the part of it each page's window holds, under one id.
        let guide = try await LiveTVGuideLoader.load(request) { query in
            if query.start == self.start, query.cursor == nil {
                // Channel a alone, cut at three hours.
                return self.page(
                    query, [("a", [self.program("a", 0, 3, id: "a-long")])], end: self.at(3), nextCursor: "b"
                )
            }
            if query.start == self.start {
                // Channel b alone, cut earlier: the pass ends at two hours.
                return self.page(query, [("b", [self.program("b", 0, 2, id: "b-long")])], end: self.at(2))
            }
            // The second pass starts at two hours, inside the time row a already has.
            return self.page(query, [
                ("a", [self.program("a", 2, 4, id: "a-long"), self.program("a", 4, 6)]),
                ("b", [self.program("b", 2, 6)]),
            ])
        }

        // Row a's long program is one block to four hours, not a block to
        // three and a gap.
        XCTAssertEqual(spans(guide, "a"), [[0, 4], [4, 6]])
        XCTAssertEqual(spans(guide, "b"), [[0, 2], [2, 6]])
    }

    func testADifferentProgramStartsWhereTheRowEndsWhenALaterPassOverlapsIt() async throws {
        let guide = try await LiveTVGuideLoader.load(request) { query in
            if query.start == self.start, query.cursor == nil {
                return self.page(query, [("a", [self.program("a", 0, 3)])], end: self.at(3), nextCursor: "b")
            }
            if query.start == self.start {
                return self.page(query, [("b", [self.program("b", 0, 2)])], end: self.at(2))
            }
            // Unavailable time on row a from two hours on, where the row
            // already holds a program to three hours.
            return self.page(query, [("a", [self.unavailable(2, 6)]), ("b", [self.program("b", 2, 6)])])
        }

        let row = try XCTUnwrap(guide.row(for: "a"))
        XCTAssertEqual(spans(guide, "a"), [[0, 3], [3, 6]])
        XCTAssertEqual(row.blocks.map { $0.program != nil }, [true, false])
        // Blocks are identified by where they start; the trimmed one must not collide.
        XCTAssertEqual(Set(row.blocks.map(\.id)).count, 2)
    }

    func testTimeItCouldNotReadShowsAsUnavailableSoEveryRowTilesTheWindow() async throws {
        // A server that answers less than the window and never says more.
        let guide = try await LiveTVGuideLoader.load(request) { query in
            self.page(query, [("a", [self.program("a", 0, 2)])])
        }

        let row = try XCTUnwrap(guide.row(for: "a"))
        XCTAssertEqual(spans(guide, "a"), [[0, 2], [2, 6]])
        XCTAssertEqual(row.blocks.map { $0.program != nil }, [true, false])
    }

    func testMeasuresTheServersClockAgainstThisDevicesForTheNowLine() async throws {
        let deviceNow = start.addingTimeInterval(240)
        let guide = try await LiveTVGuideLoader.load(request, now: { deviceNow }) { query in
            self.page(query, [])
        }
        var clock = LiveTVServerClock()
        clock.note(serverTime: try XCTUnwrap(guide.serverTime), receivedAt: try XCTUnwrap(guide.receivedAt))

        // The server says 18:10 while this device believes 18:04.
        XCTAssertEqual(clock.offset, 360)
        XCTAssertEqual(clock.serverNow(deviceNow: deviceNow.addingTimeInterval(30)), start.addingTimeInterval(630))
    }

    func testNamesWhatAChannelShowsAtAnInstantAndTheProgramAfterIt() async throws {
        let guide = try await LiveTVGuideLoader.load(request) { query in
            self.page(query, [("a", [self.program("a", 0, 1), self.unavailable(1, 2), self.program("a", 2, 6)])])
        }
        let row = try XCTUnwrap(guide.row(for: "a"))

        let found = row.nowAndNext(at: at(0.5))
        XCTAssertEqual(found.now?.start, start)
        // Unavailable time is not "next": the program after it is.
        XCTAssertEqual(found.next?.start, at(2))
        // Outside the window nothing is known.
        XCTAssertNil(row.nowAndNext(at: at(7)).now)
        XCTAssertNil(row.nowAndNext(at: at(7)).next)
    }

    func testUpNextIncludesAGroupOfClipsEvenWhenTheServerOmitsTheIndividualTitles() async throws {
        let guide = try await LiveTVGuideLoader.load(request) { query in
            let clips = LiveTVGuideCell(startAt: self.at(2), endAt: self.at(3), block: .init(programCount: 30), status: "block")
            return self.page(query, [("a", [
                self.program("a", 0, 1), self.unavailable(1, 2), clips, self.program("a", 3, 6)
            ])])
        }
        let row = try XCTUnwrap(guide.row(for: "a"))
        let next = try XCTUnwrap(row.nowAndNext(at: at(0.5)).next)
        XCTAssertEqual(next.start, at(2))
        XCTAssertEqual(next.shortProgramCount, 30)
        XCTAssertNil(next.program)
        XCTAssertEqual(row.nowAndNext(at: at(2.5)).next?.start, at(3))
    }

    func testARunOfVeryShortProgramsIsDrawnAsOneBlockAndALoneOneIsNot() async throws {
        // Twenty-second clips: at any readable scale each would be a sliver.
        let clip = 20.0 / 3600
        let guide = try await LiveTVGuideLoader.load(request) { query in
            self.page(query, [("a", [
                self.program("a", 0, 1),
                self.program("a", 1, 1 + clip), self.program("a", 1 + clip, 1 + 2 * clip),
                self.program("a", 1 + 2 * clip, 1 + 3 * clip),
                self.program("a", 1 + 3 * clip, 3),
                self.program("a", 3, 3 + clip),
                self.unavailable(3 + clip, 6),
            ])])
        }
        let drawn = try XCTUnwrap(guide.row(for: "a")).gridBlocks(shorterThan: 300)

        XCTAssertEqual(drawn.map(\.shortProgramCount), [0, 3, 0, 0, 0])
        // The run covers its programs' time exactly, so the row still tiles.
        XCTAssertEqual(drawn[1].start, at(1))
        XCTAssertEqual(drawn[1].end, at(1 + 3 * clip))
        XCTAssertEqual(drawn.last?.end, at(6))
    }

    func testTheWindowStartsOnAHalfHourBeforeNowAndStaysInsideWhatTheServerHolds() {
        let now = start.addingTimeInterval(19 * 60) // 18:19
        #if os(tvOS)
        XCTAssertEqual(LiveTVGuideLoader.windowStart(now: now), start)
        #else
        XCTAssertEqual(LiveTVGuideLoader.windowStart(now: now), start.addingTimeInterval(-1800))
        #endif

        // Earlier stops 48 hours back; Later stops where a six-hour window
        // still ends inside the 14 days the server keeps.
        let earliest = LiveTVGuideLoader.clampStart(now.addingTimeInterval(-30 * 24 * hour), now: now)
        XCTAssertGreaterThanOrEqual(earliest, now.addingTimeInterval(-LiveTVGuideLoader.pastLimit - 1800))
        XCTAssertLessThanOrEqual(earliest, now.addingTimeInterval(-LiveTVGuideLoader.pastLimit + 1800))
        let latest = LiveTVGuideLoader.clampStart(now.addingTimeInterval(30 * 24 * hour), now: now)
        XCTAssertLessThanOrEqual(
            latest.addingTimeInterval(LiveTVGuideLoader.window), now.addingTimeInterval(LiveTVGuideLoader.futureLimit)
        )
    }
}
