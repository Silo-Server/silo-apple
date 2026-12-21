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

    /// Playback drops older backdrop-sized decodes, keeps the two newest
    /// (the pages under the player) and the posters that fit the floor.
    func testPlaybackTrimDropsOlderBackdropsAndKeepsPosters() throws {
        _ = LargeDecodes.shared.drain()
        let previous = ImagePipeline.shared
        let memoryCache = ImageCache()
        memoryCache.costLimit = 30 * 1024 * 1024
        ImagePipeline.shared = ImagePipeline { $0.imageCache = memoryCache }
        defer { ImagePipeline.shared = previous }

        func image(_ width: Int, _ height: Int) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { _ in }
        }
        func request(_ name: String, _ pointSize: CGSize) throws -> ImageRequest {
            let url = try XCTUnwrap(URL(string: "https://example.test/\(name)-\(UUID().uuidString).jpg"))
            return try XCTUnwrap(PosterImageCache.displayRequest(url: url, pointSize: pointSize, scale: 2))
        }
        let hero = CGSize(width: 1228.8, height: 756)
        let card = CGSize(width: 176, height: 264)
        let backdrops = try (0..<3).map { try request("backdrop\($0)", hero) }
        let posters = try (0..<3).map { try request("poster\($0)", card) }
        let cache = ImagePipeline.shared.cache
        for request in backdrops { cache[request] = ImageContainer(image: image(400, 300)) }
        for request in posters { cache[request] = ImageContainer(image: image(100, 150)) }

        PosterImageCache.trimDecodedMemoryForPlayback()

        XCTAssertNil(cache[backdrops[0]], "the oldest backdrop is dropped")
        XCTAssertNotNil(cache[backdrops[1]])
        XCTAssertNotNil(cache[backdrops[2]])
        for poster in posters { XCTAssertNotNil(cache[poster]) }
        XCTAssertTrue(LargeDecodes.shared.drain().older.isEmpty)
    }
}
