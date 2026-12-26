#if !os(tvOS)
import XCTest
import SwiftUI
import Nuke
import Synchronization
@testable import Silo

/// Artwork loaded ahead of need gives way to pictures on screen that take
/// long, and carries on by itself once they are there.
@MainActor
final class VisibleArtworkTests: XCTestCase {
    private let stub = StubURLProtocol.Handler()
    /// Answers every download once open.
    private let server = StubURLProtocol.Gate()
    /// The picture on screen has loaded once open.
    private let picture = StubURLProtocol.Gate()
    private var window: UIWindow?

    override func setUp() async throws {
        answerOnceServerOpens()
    }

    override func tearDown() async throws {
        await server.open()
        await picture.open()
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    func testWarmUpsMakeWayForAPictureThatKeepsLoadingAndCarryOnAfterIt() async throws {
        let screen = VisibleArtwork(limits: .init(grace: .milliseconds(100)))
        let warmUps = makeWarmUps(screen)
        warmUps.startPrefetching(with: requests(["running"]))
        try await waitUntil { await self.server.waiterCount == 1 }

        beginPicture(on: screen)
        try await waitUntil { screen.isHoldingBack }
        warmUps.startPrefetching(with: requests(["new"]))
        try await waitUntil { await self.server.waiterCount == 0 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(asked, ["running"], "nothing is asked for while the picture loads")

        await picture.open()
        try await waitUntil { self.asked.count == 3 }
        XCTAssertEqual(Set(asked.dropFirst()), ["running", "new"])
    }

    /// On a fast connection look-ahead goes on as if nothing were loading.
    func testAShortLoadNeitherStopsNorDelaysAWarmUp() async throws {
        let screen = VisibleArtwork(limits: .init(grace: .seconds(2)))
        let warmUps = makeWarmUps(screen)
        warmUps.startPrefetching(with: requests(["running"]))
        try await waitUntil { self.asked == ["running"] }

        beginPicture(on: screen)
        warmUps.startPrefetching(with: requests(["new"]))
        try await waitUntil { self.asked == ["running", "new"] }
        await picture.open()
        try await Task.sleep(for: .milliseconds(2_500))
        XCTAssertEqual(asked, ["running", "new"])
        let waiting = await server.waiterCount
        XCTAssertEqual(waiting, 2, "both downloads still run")
    }

    /// The server accepts the request and never answers.
    func testAPictureThatNeverArrivesHoldsWarmUpsBackOnlyForAWhile() async throws {
        let screen = VisibleArtwork(limits: .init(grace: .milliseconds(50), longestHold: .seconds(2)))
        let warmUps = makeWarmUps(screen)
        beginPicture(on: screen)
        try await waitUntil { screen.isHoldingBack }
        warmUps.startPrefetching(with: requests(["a"]))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(asked, [])
        try await waitUntil { self.asked == ["a"] }
    }

    func testAWarmUpCancelledAfterItWasStoppedIsNotAskedForAgain() async throws {
        let screen = VisibleArtwork(limits: .init(grace: .milliseconds(50)))
        let warmUps = makeWarmUps(screen)
        warmUps.startPrefetching(with: requests(["gone"]))
        try await waitUntil { await self.server.waiterCount == 1 }
        beginPicture(on: screen)
        try await waitUntil { await self.server.waiterCount == 0 }

        warmUps.stopPrefetching(with: requests(["gone"]))
        warmUps.startPrefetching(with: requests(["kept"]))
        await picture.open()
        try await waitUntil { self.asked.contains("kept") }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(asked, ["gone", "kept"])
    }

    /// What ends a prewarm's download after a reset or a sign-out.
    func testALoadCancelledWhileItWaitsNeverStarts() async throws {
        let screen = VisibleArtwork(limits: .init(grace: .milliseconds(50)))
        beginPicture(on: screen)
        try await waitUntil { screen.isHoldingBack }
        var isWaiting = false, hasStarted = false
        let load = Task {
            isWaiting = true
            try await screen.loadAhead { hasStarted = true }
        }
        // Set in the same turn of the main actor that begins the wait.
        try await waitUntil { isWaiting }
        load.cancel()
        await picture.open()
        do {
            try await load.value
            XCTFail("the load ran")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(hasStarted)
    }

    /// Decoding artwork from disk takes nothing from the connection, and the
    /// launch puts Home's first cards on disk so that they paint at once.
    func testArtworkOnDiskIsDecodedWhileThePictureLoads() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = try DataCache(path: folder)
        let screen = VisibleArtwork(limits: .init(grace: .milliseconds(50)))
        let session = URLSessionConfiguration.ephemeral
        stub.install(into: session)
        let pipeline = makePipeline(session, disk: disk)
        let url = try XCTUnwrap(URL(string: "https://artwork.example/on-disk"))
        let poster = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
        pipeline.cache.storeCachedData(poster, for: ImageRequest(artwork: url))
        let request = try XCTUnwrap(
            PosterImageCache.displayRequest(url: url, pointSize: CGSize(width: 20, height: 30), scale: 1)
        )

        beginPicture(on: screen)
        try await waitUntil { screen.isHoldingBack }
        ArtworkWarmUps(destination: .memoryCache, priority: .normal, pipeline: pipeline, visibleArtwork: screen)
            .startPrefetching(with: [request])
        try await waitUntil { pipeline.cache.containsCachedImage(for: request, caches: .memory) }
        XCTAssertTrue(screen.isHoldingBack)
        XCTAssertEqual(asked, [])
    }

    func testStoppingDiskReadsCancelsOnlyThoseKeysAndGatesCorruptFallback() async throws {
        try await checkDiskCancellation(stopAll: false)
    }

    func testMemoryTrimCancelsDiskReadsBeforeClearingMemory() async throws {
        try await checkDiskCancellation(stopAll: true)
    }

    private func checkDiskCancellation(stopAll: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = try DataCache(path: folder)
        let session = URLSessionConfiguration.ephemeral
        stub.install(into: session)
        let log = DiskLoadLog()
        let pipeline = makePipeline(session, disk: disk, delegate: log)
        let decoder = pipeline.configuration.imageDecodingQueue
        decoder.isSuspended = true
        defer { decoder.isSuspended = false }
        let screen = VisibleArtwork(limits: .init(grace: .zero))
        beginPicture(on: screen)
        try await waitUntil { screen.isHoldingBack }
        let warmUps = ArtworkWarmUps(
            destination: .memoryCache, priority: .normal, pipeline: pipeline, visibleArtwork: screen
        )
        let png = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).pngData { context in
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
        var posters = requests(["valid", "corrupt", "retry"])
        for index in posters.indices {
            pipeline.cache.storeCachedData(index == 0 ? png : Data("bad".utf8), for: posters[index])
            posters[index].thumbnail = .init(maxPixelSize: 32)
        }
        warmUps.startPrefetching(with: posters)
        try await waitUntil { log.tasks.count == 3 }
        let reads = log.tasks
        XCTAssertTrue(reads.allSatisfy { $0.request.options.contains(.returnCacheDataDontLoad) })
        if stopAll {
            warmUps.stopPrefetching()
            pipeline.cache.removeAll(caches: .memory)
        } else {
            warmUps.stopPrefetching(with: Array(posters.prefix(2)))
        }
        decoder.isSuspended = false
        try await waitUntil { reads.allSatisfy { $0.state != .running } }
        XCTAssertEqual(reads.filter { $0.state == .cancelled }.count, stopAll ? 3 : 2)
        XCTAssertFalse(pipeline.cache.containsCachedImage(for: posters[0], caches: .memory))
        XCTAssertTrue(screen.isHoldingBack)
        XCTAssertEqual(asked, [])

        // A new key proves the download queue resumed after cancellation.
        warmUps.startPrefetching(with: requests(["control"]))
        await picture.open()
        let expected = stopAll ? ["control"] : ["control", "retry"]
        try await waitUntil { self.asked.count >= expected.count }
        XCTAssertEqual(self.asked.sorted(), expected)
        warmUps.stopPrefetching()
    }

    private final class DiskLoadLog: ImagePipeline.Delegate {
        private let recorded = Mutex<[ImageTask]>([])
        var tasks: [ImageTask] { recorded.withLock { $0 } }

        func imageTaskCreated(_ task: ImageTask, pipeline: ImagePipeline) {
            recorded.withLock { $0.append(task) }
        }
    }

    /// A fast scroll queues warm-ups for every row it passes. The rows asked
    /// for last are the ones around where it ends, so those go first, and the
    /// downloads that were stopped, the oldest of all, go last.
    func testWarmUpsAskedForWhileHeldBackGoFirstAndStoppedOnesLast() async throws {
        let screen = VisibleArtwork(limits: .init(grace: .milliseconds(50)))
        let warmUps = makeWarmUps(screen)
        let passed = ["a", "b", "c", "d"], near = ["e", "f", "g", "h"]
        warmUps.startPrefetching(with: requests(passed))
        try await waitUntil { await self.server.waiterCount == 4 }
        warmUps.startPrefetching(with: requests((1...8).map { "queued-\($0)" }))
        beginPicture(on: screen)
        try await waitUntil { await self.server.waiterCount == 0 }
        // The stopped ones are back in the queue.
        try await Task.sleep(for: .milliseconds(200))

        warmUps.startPrefetching(with: requests(near))
        await picture.open()
        try await waitUntil { self.asked.count == 8 }
        XCTAssertEqual(Set(asked.suffix(4)), Set(near))

        await server.open()
        try await waitUntil { self.asked.count == 20 }
        let queued = try XCTUnwrap(asked.firstIndex(of: "queued-1"))
        let restarted = try XCTUnwrap(asked.dropFirst(4).firstIndex { passed.contains($0) })
        XCTAssertLessThan(queued, restarted)
    }

    /// The nearest rows are asked for first, and again as the scroll nears them.
    func testWarmUpsKeepTheirOrderWhileNothingIsHeldBack() async throws {
        let warmUps = makeWarmUps(VisibleArtwork())
        warmUps.startPrefetching(with: requests(["a", "b", "c", "d"]))
        try await waitUntil { self.asked.count == 4 }
        warmUps.startPrefetching(with: requests(["nearest"]))
        let further = (1...12).map { "further-\($0)" }
        warmUps.startPrefetching(with: requests(further + ["nearest"]))

        await server.open()
        try await waitUntil { self.asked.count == 17 }
        let nearest = try XCTUnwrap(asked.firstIndex(of: "nearest"))
        let sixthFurther = try XCTUnwrap(asked.firstIndex(of: "further-6"))
        XCTAssertLessThan(nearest, sixthFurther)
    }

    /// The app's own view and gate: a load ends when it fails or its view
    /// leaves, not only when the picture arrives.
    func testAPictureOnScreenCountsUntilItFailsOrItsViewLeaves() async throws {
        let failure = StubURLProtocol.Gate()
        stub.reset()
        stub.expect(isFromThisTest) { _ in
            await failure.wait()
            return .status(404)
        }
        answerOnceServerOpens(isFromThisTest)
        // The app around the test may be loading pictures of its own.
        stub.route(StubURLProtocol.any) { _ in .status(404) }
        let session = URLSessionConfiguration.ephemeral
        stub.install(into: session)
        let previous = ImagePipeline.shared
        ImagePipeline.shared = makePipeline(session)
        defer { ImagePipeline.shared = previous }
        try await waitUntil { !VisibleArtwork.shared.isHoldingBack }

        try show(artworkView())
        try await waitUntil { VisibleArtwork.shared.isHoldingBack }
        await failure.open()
        try await waitUntil { !VisibleArtwork.shared.isHoldingBack }

        // The server never answers this one.
        try show(artworkView())
        try await waitUntil { VisibleArtwork.shared.isHoldingBack }
        window?.rootViewController = UIViewController()
        try await waitUntil { !VisibleArtwork.shared.isHoldingBack }
    }

    // MARK: - Helpers

    private var asked: [String] { stub.requests.map { String($0.path.dropFirst()) } }

    private let isFromThisTest: StubURLProtocol.Matcher = { $0.url?.host == "artwork.example" }

    private func answerOnceServerOpens(_ matcher: @escaping StubURLProtocol.Matcher = StubURLProtocol.any) {
        let server = server
        stub.route(matcher) { _ in
            await server.wait()
            return .text("artwork")
        }
    }

    private func makeWarmUps(_ screen: VisibleArtwork) -> ArtworkWarmUps {
        let session = URLSessionConfiguration.ephemeral
        stub.install(into: session)
        return ArtworkWarmUps(
            destination: .diskCache, priority: .low, pipeline: makePipeline(session), visibleArtwork: screen
        )
    }

    private func makePipeline(
        _ session: URLSessionConfiguration, disk: DataCache? = nil, delegate: (any ImagePipeline.Delegate)? = nil
    ) -> ImagePipeline {
        var configuration = ImagePipeline.Configuration()
        configuration.dataLoader = DataLoader(configuration: session)
        configuration.imageCache = ImageCache()
        configuration.dataCache = disk
        return ImagePipeline(configuration: configuration, delegate: delegate)
    }

    private func requests(_ names: [String]) -> [ImageRequest] {
        names.map { ImageRequest(url: URL(string: "https://artwork.example/\($0)")) }
    }

    private func beginPicture(on screen: VisibleArtwork) {
        let picture = picture
        screen.began { await picture.wait() }
    }

    private func artworkView() -> some View {
        AsyncImageView(
            url: "https://artwork.example/\(UUID().uuidString)", targetSize: CGSize(width: 60, height: 90)
        )
    }

    private func show(_ view: some View) throws {
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 120, height: 180))
        window.rootViewController = UIHostingController(rootView: view.frame(width: 60, height: 90))
        window.isHidden = false
        window.layoutIfNeeded()
        self.window?.isHidden = true
        self.window = window
    }

    private func waitUntil(
        file: StaticString = #filePath, line: UInt = #line, _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while await !condition() {
            guard ContinuousClock.now < deadline else {
                return XCTFail("condition not met in time; asked for \(asked)", file: file, line: line)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
#endif
