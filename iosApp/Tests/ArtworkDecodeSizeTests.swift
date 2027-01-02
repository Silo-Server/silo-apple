import XCTest
import Nuke
@testable import Silo

final class ArtworkDecodeSizeTests: XCTestCase {
    func testCardsAFewPointsApartShareOneDecode() throws {
        // iPhone grid cards are a few points narrower than standard on smaller screens.
        let narrow = try XCTUnwrap(PosterImageCache.decodePixelSize(forPointSize: CGSize(width: 115, height: 189.75), scale: 3))
        let wide = try XCTUnwrap(PosterImageCache.decodePixelSize(forPointSize: CGSize(width: 120, height: 198), scale: 3))
        XCTAssertEqual(narrow, wide)
    }

    func testDecodeCoversTheDrawnSizeAndKeepsItsShape() throws {
        let drawn = CGSize(width: 176 * 2, height: 264 * 2)
        let decode = try XCTUnwrap(PosterImageCache.decodePixelSize(forPointSize: CGSize(width: 176, height: 264), scale: 2))
        XCTAssertGreaterThanOrEqual(decode.width, drawn.width)
        XCTAssertGreaterThanOrEqual(decode.height, drawn.height)
        XCTAssertEqual(decode.width / decode.height, drawn.width / drawn.height, accuracy: 0.01)
        XCTAssertLessThan(decode.height, drawn.height * 1.27)
    }

    func testEmptyLayoutHasNoDecode() {
        XCTAssertNil(PosterImageCache.decodePixelSize(forPointSize: .zero, scale: 2))
    }

    func testLargerDecodeInMemoryServesSmallerCard() throws {
        let previous = ImagePipeline.shared
        ImagePipeline.shared = ImagePipeline { $0.imageCache = ImageCache() }
        defer { ImagePipeline.shared = previous }

        let url = try XCTUnwrap(URL(string: "https://example.test/variant-\(UUID().uuidString).jpg"))
        let large = try XCTUnwrap(PosterImageCache.displayRequest(url: url, pointSize: CGSize(width: 260, height: 390), scale: 2))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 15)).image { _ in }
        ImagePipeline.shared.cache[large] = ImageContainer(image: image)

        let smallCard = try XCTUnwrap(PosterImageCache.decodePixelSize(forPointSize: CGSize(width: 176, height: 264), scale: 2))
        let served = try XCTUnwrap(PosterImageCache.cachedVariant(of: url, for: smallCard))
        XCTAssertTrue(served.isSufficient)

        let hugeCard = try XCTUnwrap(PosterImageCache.decodePixelSize(forPointSize: CGSize(width: 600, height: 900), scale: 2))
        let placeholder = try XCTUnwrap(PosterImageCache.cachedVariant(of: url, for: hugeCard))
        XCTAssertFalse(placeholder.isSufficient)
    }

    // MARK: - Playback floor (#1513)

    /// Playback keeps a third of the decoded-image budget, so the detail page
    /// and Home row behind the player are still in memory when it closes.
    func testPlaybackKeepsAThirdOfTheBudget() {
        let floor = PosterImageCache.playbackFloor(
            costLimit: 96 * 1024 * 1024, countLimit: 180, availableMemory: 1024 * 1024 * 1024
        )
        XCTAssertEqual(floor.cost, 32 * 1024 * 1024)
        XCTAssertEqual(floor.count, 60)
    }

    /// With little headroom left, the floor shrinks to an eighth of it.
    func testPlaybackFloorShrinksWithLittleHeadroom() {
        let floor = PosterImageCache.playbackFloor(
            costLimit: 160 * 1024 * 1024, countLimit: 280, availableMemory: 128 * 1024 * 1024
        )
        XCTAssertEqual(floor.cost, 16 * 1024 * 1024)
        XCTAssertEqual(floor.count, 93)
    }

    /// An unknown headroom (0) leaves the budget's third.
    func testPlaybackFloorIgnoresUnknownHeadroom() {
        let floor = PosterImageCache.playbackFloor(costLimit: 96 * 1024 * 1024, countLimit: 180, availableMemory: 0)
        XCTAssertEqual(floor.cost, 32 * 1024 * 1024)
    }

    /// Playback drops older backdrop-sized decodes and keeps the two newest
    /// (the pages under the player) while it trims the rest to the floor,
    /// including on a second playback start with no artwork drawn between.
    @MainActor
    func testPlaybackTrimKeepsNewestBackdropsUnderPressure() throws {
        // Create the static prefetcher on the app's pipeline first, so the
        // trim below doesn't bind it to this test's pipeline for good.
        PosterImageCache.trimDecodedMemory()
        let previous = ImagePipeline.shared
        // A 12.5 MB budget: a 4.2 MB floor, smaller than the two kept
        // backdrops (2.4 MB each) and than the posters (20 × 240 KB).
        let memoryCache = ImageCache()
        memoryCache.costLimit = 12_500_000
        memoryCache.entryCostLimit = 1
        ImagePipeline.shared = ImagePipeline { $0.imageCache = memoryCache }
        defer { ImagePipeline.shared = previous }

        func image(_ width: Int, _ height: Int) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            // Colour, so the renderer picks a 4-byte-per-pixel format.
            return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
                UIColor(red: 0.8, green: 0.3, blue: 0.2, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
        func request(_ name: String, _ pointSize: CGSize) throws -> ImageRequest {
            let url = try XCTUnwrap(URL(string: "https://example.test/\(name)-\(UUID().uuidString).jpg"))
            return try XCTUnwrap(PosterImageCache.displayRequest(url: url, pointSize: pointSize, scale: 2))
        }
        let hero = CGSize(width: 1228.8, height: 756)
        let card = CGSize(width: 176, height: 264)
        let backdrops = try (0..<3).map { try request("backdrop\($0)", hero) }
        // The newest request, but never stored: a warm-up focus moved past.
        _ = try request("cancelled", hero)
        let posters = try (0..<20).map { try request("poster\($0)", card) }
        let cache = ImagePipeline.shared.cache
        // Posters first, so the cache's own oldest-first sweep would take
        // them and spare the oldest backdrop if the trim didn't remove it.
        for request in posters { cache[request] = ImageContainer(image: image(200, 300)) }
        for request in backdrops { cache[request] = ImageContainer(image: image(1000, 600)) }

        PosterImageCache.trimDecodedMemoryForPlayback()

        XCTAssertNil(cache[backdrops[0]], "the oldest backdrop is dropped")
        XCTAssertNotNil(cache[backdrops[1]])
        XCTAssertNotNil(cache[backdrops[2]])
        XCTAssertTrue(posters.contains { cache[$0] == nil }, "the floor evicted some posters")
        XCTAssertTrue(posters.contains { cache[$0] != nil }, "and kept others")
        XCTAssertLessThanOrEqual(memoryCache.totalCost, 12_500_000 / 3 + 2 * 1000 * 600 * 4)

        // Autoplay or a retry starts playback again with nothing drawn between.
        PosterImageCache.trimDecodedMemoryForPlayback()

        XCTAssertNotNil(cache[backdrops[1]])
        XCTAssertNotNil(cache[backdrops[2]])
    }

    /// The root hero's first artwork asks for full-size decodes only, so a
    /// card's smaller decode of it is never stretched across the hero.
    func testCachedVariantCanRefuseSmallerDecodes() throws {
        let previous = ImagePipeline.shared
        ImagePipeline.shared = ImagePipeline { $0.imageCache = ImageCache() }
        defer { ImagePipeline.shared = previous }

        let url = try XCTUnwrap(URL(string: "https://example.test/\(UUID().uuidString).jpg"))
        let cardSize = CGSize(width: 360, height: 200)
        let heroSize = CGSize(width: 1228.8, height: 756)
        let heroPixels = try XCTUnwrap(PosterImageCache.decodePixelSize(forPointSize: heroSize, scale: 1.6))
        let card = try XCTUnwrap(PosterImageCache.displayRequest(url: url, pointSize: cardSize, scale: 2))
        let hero = try XCTUnwrap(PosterImageCache.displayRequest(url: url, pointSize: heroSize, scale: 1.6))
        let cache = ImagePipeline.shared.cache
        cache[card] = ImageContainer(image: UIImage())

        XCTAssertEqual(PosterImageCache.cachedVariant(of: url, for: heroPixels)?.isSufficient, false)
        XCTAssertNil(PosterImageCache.cachedVariant(of: url, for: heroPixels, allowsSmaller: false))

        cache[hero] = ImageContainer(image: UIImage())
        XCTAssertEqual(
            PosterImageCache.cachedVariant(of: url, for: heroPixels, allowsSmaller: false)?.isSufficient, true
        )
    }
}
