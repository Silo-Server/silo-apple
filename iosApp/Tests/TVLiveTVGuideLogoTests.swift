#if os(tvOS)
import Nuke
import SwiftUI
import XCTest
@testable import Silo

/// The guide recycles its cells, and a recycled cell can draw a logo that is
/// already in memory without a new `onAppear` (#1646).
@MainActor
final class TVLiveTVGuideLogoTests: XCTestCase {
    private var previousPipeline: ImagePipeline?
    private var window: UIWindow?
    private var channels: [LiveTVChannel] = []

    override func setUp() async throws {
        previousPipeline = ImagePipeline.shared
        ImagePipeline.shared = ImagePipeline { $0.imageCache = ImageCache() }
    }

    override func tearDown() async throws {
        window?.isHidden = true
        if let previousPipeline { ImagePipeline.shared = previousPipeline }
    }

    func testNoInitialsShowBehindATransparentLogoAfterScrolling() async throws {
        channels = try lineup(signature: nil)
        let store = makeStore()
        defer { store.reset() }
        store.selectTVView(.fullGuide)
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: TVLiveTVGuideView(
            focusRequest: 1, onTopMenuFocusRequest: {}, store: store
        ).environment(AppRouter()).environmentObject(OverlayPrefsStore.shared).environment(\.scenePhase, .active))
        window.windowLevel = .alert + 1
        window.makeKeyAndVisible()
        self.window = window
        try await wait("Channels without a logo show their initials") { try self.whitePixelsOnTiles() > 0 }

        channels = try lineup(signature: 1)
        store.reloadGuide()
        try await wait("The logos replace them") { try self.whitePixelsOnTiles() == 0 }

        // The server signs the logos again at each read.
        channels = try lineup(signature: 2)
        store.reloadGuide()
        try await wait("The guide has the newly signed logos") {
            store.guide?.rows.map(\.channel.logoUrl) == self.channels.map(\.logoUrl)
        }
        let list = try XCTUnwrap(scrollViews(in: window).first { !($0 is UICollectionView) && $0.contentSize.height > 1500 })
        for step in [20.0, -20] {
            for _ in 0..<56 {
                list.contentOffset.y += step
                try await Task.sleep(for: .milliseconds(16))
            }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(try whitePixelsOnTiles(), 0, step > 0 ? "Scrolled down" : "Scrolled back up")
        }
    }

    /// Channels on blue tiles. Their logos are in memory and wholly transparent.
    private func lineup(signature: Int?) throws -> [LiveTVChannel] {
        let clear = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 60)).image { _ in }
        return try (0..<60).map { index in
            var logo: String?
            if let signature {
                let url = "https://artwork.example/api/v2/artwork/tv/c\(index)/logo/w300.r1.png?exp=1&sig=s\(signature)"
                let request = try XCTUnwrap(PosterImageCache.displayRequest(
                    url: XCTUnwrap(URL(string: url)), pointSize: CGSize(width: 60, height: 60), scale: 3
                ))
                ImagePipeline.shared.cache[request] = ImageContainer(image: clear)
                logo = url
            }
            return LiveTVChannel(id: "c\(index)", number: String(index), name: "Harbor Station", color: "blue", logoUrl: logo)
        }
    }

    private func makeStore() -> LiveTVStore {
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.firstPage = { LiveTVChannelList(items: self.channels, lineupRevision: "1") }
        service.channels = { LiveTVChannelList(items: self.channels, lineupRevision: "1") }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "1") }
        service.readSettings = { LiveTVSettings() }
        service.refreshCapability = {}
        service.observeEvents = { _ in }
        service.program = { _ in throw LiveTVFixtures.notFound }
        service.guidePage = { query in
            let rows = self.channels.map { channel in
                LiveTVGuideRow(channel: channel, cells: [LiveTVGuideCell(
                    startAt: query.start, endAt: query.end, status: "program",
                    program: LiveTVFixtures.program("p-" + channel.id, channelId: channel.id, start: query.start, end: query.end)
                )])
            }
            return LiveTVGuidePage(items: rows, page: .init(hasMore: false), lineupRevision: "1", start: query.start, end: query.end,
                                   serverTime: .now, timezone: "UTC", position: .init(offset: 0))
        }
        return LiveTVStore(service: service)
    }

    /// The initials are the only white in the middle of the column of tiles,
    /// below the first row, which has focus.
    private func whitePixelsOnTiles() throws -> Int {
        let window = try XCTUnwrap(window), tiles = CGRect(x: 180, y: 700, width: 36, height: 300)
        let image = try XCTUnwrap(UIGraphicsImageRenderer(bounds: tiles).image { _ in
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

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }

    private func wait(_ what: String, line: UInt = #line, _ ready: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while try !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(try ready(), what, line: line)
    }
}
#endif
