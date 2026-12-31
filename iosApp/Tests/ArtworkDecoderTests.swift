#if os(tvOS)
import ImageIO
import Nuke
import UniformTypeIdentifiers
import XCTest
@testable import Silo

@MainActor
final class ArtworkDecoderTests: XCTestCase {
    private let url = URL(string: "https://tv.example/artwork.jpg")!

    /// A file far larger than asked for comes out exactly as the pipeline's own
    /// decoder draws it, also from one that is stored on its side.
    func testALargeFileIsReducedAsByThePipeline() throws {
        for orientation in [CGImagePropertyOrientation.up, .right] {
            let data = try artwork(CGSize(width: 3840, height: 2160), orientation)
            let expected = try XCTUnwrap(hero().thumbnail?.makeThumbnail(with: data)?.cgImage)
            let image = try XCTUnwrap(decode(data, hero()).image.cgImage)

            XCTAssertEqual([image.width, image.height], [expected.width, expected.height])
            XCTAssertEqual(image.dataProvider?.data, expected.dataProvider?.data)
        }
    }

    func testAFileCloseToTheSizeAskedForKeepsIts() throws {
        let card = try XCTUnwrap(PosterImageCache.displayRequest(url: url, pointSize: CGSize(width: 176, height: 264), scale: 2))
        for (request, file) in [
            (try hero(), CGSize(width: 2560, height: 1440)),
            // Just under half as many pixels again as the 430 × 645 asked for.
            (card, CGSize(width: 526, height: 789)),
            // Smaller than asked for.
            (card, CGSize(width: 300, height: 450)),
        ] {
            let image = try XCTUnwrap(decode(artwork(file), request).image.cgImage)
            XCTAssertEqual([image.width, image.height], [Int(file.width), Int(file.height)])
        }
        let reduced = try XCTUnwrap(decode(artwork(CGSize(width: 528, height: 792)), card).image.cgImage)
        XCTAssertEqual([reduced.width, reduced.height], [430, 645])
    }

    /// The tint is sampled from the same thumbnail as without a hero.
    func testAHeroBringsItsPaletteSample() throws {
        for width in [2560, 3840] {
            let data = try artwork(CGSize(width: width, height: width * 9 / 16))
            let sample = try XCTUnwrap(decode(data, hero()).userInfo[.paletteSample] as? UIImage)
            let expected = try XCTUnwrap(
                PosterImageCache.paletteSampleRequest(for: url).thumbnail?.makeThumbnail(with: data)
            )
            XCTAssertEqual(sample.cgImage?.width, 64)
            XCTAssertEqual(HeroBackdropPalette.samplePixels(from: sample), HeroBackdropPalette.samplePixels(from: expected))
        }
    }

    private func hero() throws -> ImageRequest {
        try XCTUnwrap(PosterImageCache.displayRequest(url: url, pointSize: CGSize(width: 1229, height: 756), scale: 1.6))
    }

    private func decode(_ data: Data, _ request: ImageRequest) throws -> ImageContainer {
        try XCTUnwrap(ArtworkDecoder(context: ImageDecodingContext(request: request, data: data))).decode(data)
    }

    /// A picture of `size`, stored turned when `orientation` says so.
    private func artwork(_ size: CGSize, _ orientation: CGImagePropertyOrientation = .up) throws -> Data {
        let stored = orientation == .up ? size : CGSize(width: size.height, height: size.width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: stored, format: format).image { context in
            for step in 0..<16 {
                UIColor(hue: CGFloat(step) / 16, saturation: 0.8, brightness: 0.9, alpha: 1).setFill()
                context.fill(CGRect(x: stored.width * CGFloat(step) / 16, y: 0, width: stored.width / 16, height: stored.height))
            }
        }
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let properties = [kCGImagePropertyOrientation: orientation.rawValue] as CFDictionary
        CGImageDestinationAddImage(destination, try XCTUnwrap(image.cgImage), properties)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
#endif
