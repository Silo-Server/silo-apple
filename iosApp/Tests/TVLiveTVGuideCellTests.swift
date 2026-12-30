#if os(tvOS)
import SwiftUI
import XCTest
@testable import Silo

/// Where a guide cell draws a program's words.
@MainActor
final class TVLiveTVGuideCellTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws { window?.isHidden = true }

    /// "North Ward Stories" fits a half-hour cell, but not with New beside it.
    /// New goes beside the episode, and the title is not cut short.
    func testTheMarkOfAnEpisodeMakesWayForItsTitle() async throws {
        var service = LiveTVService.live
        let channels = (0..<12).map { LiveTVChannel(id: "c\($0)", number: String($0), name: "Station \($0)") }
        service.supportsLive = { true }
        service.firstPage = { LiveTVChannelList(items: channels, lineupRevision: "1") }
        service.channels = { LiveTVChannelList(items: channels, lineupRevision: "1") }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "1") }
        service.readSettings = { LiveTVSettings() }
        service.refreshCapability = {}
        service.observeEvents = { _ in }
        service.program = { _ in throw LiveTVFixtures.notFound }
        service.guidePage = { query in
            let rows = channels.map { channel in
                let starts = Array(stride(from: query.start, to: query.end, by: 1800))
                return LiveTVGuideRow(channel: channel, cells: starts.enumerated().map { index, start in
                    let end = min(query.end, start.addingTimeInterval(1800))
                    return LiveTVGuideCell(startAt: start, endAt: end, status: "program", program: LiveTVProgram(
                        id: "p\(index)-\(channel.id)", channelId: channel.id, startAt: start, endAt: end,
                        title: "North Ward Stories", seasonNumber: 2, episodeNumber: 5, isNew: true, kind: "series"
                    ))
                })
            }
            return LiveTVGuidePage(items: rows, page: .init(hasMore: false), lineupRevision: "1", start: query.start, end: query.end,
                                   serverTime: .now, timezone: "UTC", position: .init(offset: 0))
        }
        let store = LiveTVStore(service: service)
        defer { store.reset() }
        store.selectTVView(.fullGuide)
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: TVLiveTVGuideView(
            focusRequest: 1, onTopMenuFocusRequest: {}, store: store
        ).environment(AppRouter()).environmentObject(OverlayPrefsStore.shared).environment(\.scenePhase, .active))
        window.windowLevel = .alert + 1
        window.makeKeyAndVisible()
        self.window = window

        // Whole cells of the third row, away from the row with focus.
        var cells: [CGRect] = []
        let deadline = ContinuousClock.now + .seconds(6)
        while cells.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            let frames: [CGRect] = collectionViews(in: window).flatMap { list in
                list.visibleCells.map { $0.convert($0.bounds, to: window) }
            }
            let all = frames.filter { frame in
                frame.minX > 500 && frame.maxX < 1900 && frame.maxY < 1000 && frame.width > 200 && frame.width < 300
            }
            let rows = Set(all.map { $0.minY }).sorted()
            if rows.count > 3 { cells = all.filter { $0.minY == rows[2] } }
        }
        XCTAssertFalse(cells.isEmpty)
        try await Task.sleep(for: .milliseconds(500))
        for cell in cells {
            let (title, episode) = cell.divided(atDistance: 37, from: .minYEdge)
            XCTAssertGreaterThan(try brightPixels(in: title.insetBy(dx: 12, dy: 4)), 0, "The title is on the first line")
            let afterEpisode = CGRect(x: cell.minX + 90, y: episode.minY + 4, width: 60, height: 28)
            XCTAssertGreaterThan(try brightPixels(in: afterEpisode), 0, "New is on the second")
        }
    }

    private func collectionViews(in view: UIView) -> [UICollectionView] {
        ((view as? UICollectionView).map { [$0] } ?? []) + view.subviews.flatMap(collectionViews)
    }

    private func brightPixels(in area: CGRect) throws -> Int {
        let window = try XCTUnwrap(window)
        let image = try XCTUnwrap(UIGraphicsImageRenderer(bounds: area).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return stride(from: 0, to: pixels.count, by: 4).filter { min(pixels[$0], pixels[$0 + 1], pixels[$0 + 2]) > 200 }.count
    }
}
#endif
