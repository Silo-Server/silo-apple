import SwiftUI
import XCTest
@testable import Silo

/// A guide grid builds what the screen shows, not what the lineup holds. A
/// lineup at the server's ceiling must cost a screenful.
@MainActor
final class LiveTVGridWindowTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_767_376_800) // 2026-01-02T18:00:00Z

    /// `channels` channels of back-to-back programs `minutes` long, six hours each.
    private func lineup(channels: Int, minutes: Double) -> LiveTVGuideWindow {
        let count = Int(360 / minutes)
        let rows = (0..<channels).map { index -> LiveTVGuideChannelRow in
            let id = "c\(index)"
            let blocks = (0..<count).map { slot -> LiveTVGuideBlock in
                let from = start.addingTimeInterval(Double(slot) * minutes * 60)
                let to = from.addingTimeInterval(minutes * 60)
                return LiveTVGuideBlock(
                    channelId: id, start: from, end: to,
                    program: LiveTVProgram(id: "\(id)-\(slot)", channelId: id, startAt: from, endAt: to, title: "Program \(slot)")
                )
            }
            return LiveTVGuideChannelRow(channel: LiveTVChannel(id: id, number: String(index + 1), name: "Channel \(index + 1)"), blocks: blocks)
        }
        return LiveTVGuideWindow(
            rows: rows, start: start, end: start.addingTimeInterval(6 * 3600), lineupRevision: "rev", timezone: "UTC"
        )
    }

    func testGroupedProgramsHaveOneLabelAndRangeWithoutTheFirstProgramsDetail() throws {
        let row = lineup(channels: 1, minutes: 2).rows[0]
        let group = try XCTUnwrap(row.gridBlocks(shorterThan: LiveTVGuideBlock.shortProgram).first)
        XCTAssertNil(group.detailProgram)
        XCTAssertEqual(group.shownRange.end, row.blocks.last?.end)
        let cell = LiveTVGuideCell(startAt: group.start, endAt: group.end,
                                   block: .init(programCount: group.shortProgramCount), status: "block")
        let remote = LiveTVGuideBlock(channelId: row.id, cell: cell)
        let locale = Locale(identifier: "en")
        XCTAssertNotNil(remote.gridTitle(locale: locale))
        XCTAssertEqual(remote.gridTitle(locale: locale), group.gridTitle(locale: locale))
        XCTAssertNil(remote.detailProgram)
    }

    func testSelectionResolvesGroupedProgramsOutsideTheVisibleRowsAfterRefresh() throws {
        var guide = lineup(channels: 50, minutes: 2)
        let row = try XCTUnwrap(guide.rows.last)
        let selection = LiveTVGuideSelection(row.blocks[0])
        guide.rows[49].blocks.removeLast()
        let selected = try XCTUnwrap(selection.resolve(in: guide))
        XCTAssertEqual(selected.row.id, row.id)
        XCTAssertEqual(selected.block.shortProgramCount, row.blocks.count - 1)
        guide.rows.removeLast()
        XCTAssertNil(selection.resolve(in: guide))
    }

    func testSelectionStaysOnAProgramWhoseStartTheNextWindowCuts() throws {
        var guide = lineup(channels: 1, minutes: 120)
        let selection = LiveTVGuideSelection(guide.rows[0].blocks[0])
        // The clock moved the window on by half an hour, into the program.
        guide.start = start.addingTimeInterval(LiveTVGuideLoader.step)
        guide.rows[0].blocks[0].start = guide.start
        XCTAssertEqual(selection.resolve(in: guide)?.block.program?.id, "c0-0")
    }

    func testARowBuildsOnlyTheProgramsInsideTheTimeOnScreen() {
        let row = lineup(channels: 1, minutes: 5).rows[0]
        // Scrolled one hour in, with ninety minutes on screen.
        let window = LiveTVGridWindow(firstStep: 2, stepCount: 3)

        let built = window.slice(of: row.blocks, guideStart: start)

        // One half hour of margin each side: 00:30 to 03:00.
        XCTAssertEqual(built.leading, 1800)
        XCTAssertEqual(built.blocks.first?.start, start.addingTimeInterval(1800))
        XCTAssertEqual(built.blocks.last?.end, start.addingTimeInterval(3 * 3600))
        XCTAssertEqual(built.blocks.count, 30)
        XCTAssertEqual(row.blocks.count, 72)
    }

    func testAProgramThatSpansTheWholeWindowIsStillBuilt() {
        let block = LiveTVGuideBlock(channelId: "c", start: start, end: start.addingTimeInterval(6 * 3600), program: nil)
        let built = LiveTVGridWindow(firstStep: 6, stepCount: 2).slice(of: [block], guideStart: start)
        XCTAssertEqual(built.blocks.count, 1)
        XCTAssertEqual(built.leading, 0)
    }

    func testScrollingInsideOneHalfHourKeepsTheSameWindow() {
        let step = 126.0 // a half hour on a phone
        let a = LiveTVGridWindow.visible(offset: 130, viewport: 300, stepWidth: step)
        let b = LiveTVGridWindow.visible(offset: 240, viewport: 300, stepWidth: step)
        XCTAssertEqual(a.firstStep, 1)
        XCTAssertEqual(a.firstStep, b.firstStep)
    }

    func testGuideLabelsUseTheVisiblePartOfEverySlotBetweenHalfHourTicks() {
        let scroll = LiveTVGridScroll()
        scroll.update(x: 126, viewportWidth: 576, stepWidth: 180)
        XCTAssertEqual(scroll.visibleContent(start: 0, width: 360), 126..<360)
        XCTAssertEqual(scroll.visibleContent(start: 360, width: 360), 0..<342)
        XCTAssertTrue(scroll.visibleContent(start: 720, width: 360).isEmpty)
        let window = scroll.window
        scroll.update(x: 170, viewportWidth: 514, stepWidth: 180)
        XCTAssertEqual(scroll.window, window)
        XCTAssertEqual(scroll.visibleContent(start: 0, width: 360), 170..<360)
        XCTAssertTrue(scroll.visibleContent(start: 0, width: 90).isEmpty)
    }

    /// Cells away from the edges answer without reading the offset. They must
    /// answer what the offset says, at every point of a scroll.
    func testWhatACellShowsMatchesTheOffsetAtEveryPointOfAScroll() {
        let step = 270.0, viewport = 1400.0
        let scroll = LiveTVGridScroll()
        for x in stride(from: 0.0, through: 1900, by: 7.5) {
            scroll.update(x: x, viewportWidth: viewport, stepWidth: step)
            for (start, width) in [(0.0, 270.0), (0, 3240), (135, 18), (270, 540), (540, 225), (1080, 270), (1350, 810), (2700, 540)] {
                let lower = min(width, max(0, x - start)), upper = min(width, max(lower, x + viewport - start))
                let shown = scroll.visibleContent(start: start, width: width)
                XCTAssertEqual(shown.isEmpty, lower == upper, "\(start) at \(x)")
                if lower < upper { XCTAssertEqual(shown, lower..<upper, "\(start) at \(x)") }
            }
            let hidden = (0..<12).filter { Double($0) * step + LiveTVGridScroll.tickInset < x }.count
            XCTAssertEqual(scroll.hiddenTicks, hidden, "At \(x)")
        }
    }

    func testChannelFocusAfterSteppingOutsideASavedSearch() {
        let harbor = LiveTVOnNowItem(channel: LiveTVChannel(id: "1", name: "Harbor News"))
        let summit = LiveTVOnNowItem(channel: LiveTVChannel(id: "2", name: "Summit Sports"))
        XCTAssertEqual(LiveTVListing.initialFocus(in: [harbor, summit], tunedID: "2"), "2")
        XCTAssertEqual(LiveTVListing.initialFocus(in: [harbor], tunedID: "2"), "1")
        XCTAssertNil(LiveTVListing.initialFocus(in: [], tunedID: "2"))
    }

    func testScheduledLineupSearchMatchesWordsAcrossNumberNameAndCallSign() {
        let harbor = LiveTVChannel(id: "h", number: "12", name: "Hárbor News", callsign: "HN")
        let sports = LiveTVChannel(id: "s", number: "2", name: "Harbor Sports")
        let lineup = [harbor, sports]
        XCTAssertEqual(lineup.filter(LiveTVChannelSearch("  hArbor  12 HN ").matches), [harbor])
        XCTAssertEqual(lineup.filter(LiveTVChannelSearch("  ").matches), lineup)
        XCTAssertTrue(lineup.filter(LiveTVChannelSearch("News Sports").matches).isEmpty)
    }

    func testOnNowUsesTheFirstClipIDThroughoutAGroup() {
        let guide = lineup(channels: 1, minutes: 2)
        let marks = guide.onNowBlockIds(at: start.addingTimeInterval(3 * 3600))
        XCTAssertEqual(marks["c0"], guide.rows[0].blocks.first?.id)
    }

    func testTheOnNowMarksNameOneBlockAChannelAndNothingOutsideTheWindow() {
        let guide = lineup(channels: 3, minutes: 30)
        let marks = guide.onNowBlockIds(at: start.addingTimeInterval(45 * 60))
        XCTAssertEqual(marks.count, 3)
        XCTAssertEqual(marks["c1"], guide.rows[1].blocks[1].id)
        XCTAssertTrue(guide.onNowBlockIds(at: start.addingTimeInterval(7 * 3600)).isEmpty)
    }

    #if os(iOS)
    /// The grid itself, on a phone-sized screen, over 500 channels of
    /// five-minute programs (36,000 programs). Building every cell took the
    /// whole lineup; this bound fails long before that.
    func testAPhoneSizedGridOfFiveHundredDenseChannelsLaysOutInScreenfulTime() throws {
        let guide = lineup(channels: 500, minutes: 5)
        let store = LiveTVStore(
            service: LiveTVService(
                channels: { throw LiveTVFixtures.notFound }, collections: { _ in throw LiveTVFixtures.notFound },
                guidePage: { _ in throw LiveTVFixtures.notFound }, program: { _ in throw LiveTVFixtures.notFound },
                channel: { _ in throw LiveTVFixtures.notFound }, tune: { _ in throw LiveTVFixtures.notFound },
                setFavorite: { _, _ in }, setCollectionHidden: { _, _ in },
                readSettings: { LiveTVSettings() }, writeLastChannel: { _ in }
            ),
            scheduler: LiveTVManualScheduler()
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let metrics = LiveTVGridMetrics.compact(width: window.bounds.width)
        XCTAssertEqual(metrics.channelColumnWidth + metrics.width(of: 3600), window.bounds.width, accuracy: 0.5)
        let grid = LiveTVGuideGrid(
            guide: guide, store: store, metrics: metrics,
            onSelect: { _ in }, onWatch: { _ in }, onToggleFavorite: { _ in }
        )
        let host = UIHostingController(rootView: grid)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let began = CFAbsoluteTimeGetCurrent()
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.view.layoutIfNeeded()
        let seconds = CFAbsoluteTimeGetCurrent() - began

        print("[LiveTVGridWindowTests] 500 channels x 72 programs, first layout: \(String(format: "%.3f", seconds)) s")
        XCTAssertLessThan(seconds, 3)
    }
    #endif
}
