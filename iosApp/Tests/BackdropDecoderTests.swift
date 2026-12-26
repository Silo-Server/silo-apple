#if os(tvOS)
import ImageIO
import Nuke
import UniformTypeIdentifiers
import XCTest
@testable import Silo

@MainActor
final class BackdropDecoderTests: XCTestCase {
    private let url = URL(string: "https://tv.example/backdrop.jpg")!

    /// The hero must look exactly as the pipeline's own decoder draws it, also
    /// from a file that is stored on its side.
    func testBackdropMatchesThePipelinesOwnDecoder() throws {
        for orientation in [CGImagePropertyOrientation.up, .right] {
            let data = try artwork(orientation)
            let request = try XCTUnwrap(PosterImageCache.heroBackdropRequest(for: url))
            let expected = try XCTUnwrap(request.thumbnail?.makeThumbnail(with: data)?.cgImage)
            let decoded = try decode(data, request)
            let image = try XCTUnwrap(decoded.image.cgImage)

            XCTAssertEqual([image.width, image.height], [expected.width, expected.height])
            XCTAssertEqual(image.dataProvider?.data, expected.dataProvider?.data)
        }
    }

    /// The tint is sampled from the same thumbnail as without a hero.
    func testBackdropBringsItsPaletteSample() throws {
        let data = try artwork(.up)
        let decoded = try decode(data, XCTUnwrap(PosterImageCache.heroBackdropRequest(for: url)))
        let sample = try XCTUnwrap(decoded.userInfo[.paletteSample] as? UIImage)
        let expected = try XCTUnwrap(
            PosterImageCache.paletteSampleRequest(for: url).thumbnail?.makeThumbnail(with: data)
        )
        XCTAssertEqual(sample.cgImage?.width, 64)
        XCTAssertEqual(HeroBackdropPalette.samplePixels(from: sample), HeroBackdropPalette.samplePixels(from: expected))
    }

    func testCardsKeepThePipelinesDecoder() throws {
        let request = try XCTUnwrap(PosterImageCache.displayRequest(
            url: url, pointSize: CGSize(width: 260, height: 390), scale: 2
        ))
        XCTAssertNil(BackdropDecoder(context: ImageDecodingContext(request: request, data: Data())))
    }

    private func decode(_ data: Data, _ request: ImageRequest) throws -> ImageContainer {
        try XCTUnwrap(BackdropDecoder(context: ImageDecodingContext(request: request, data: data))).decode(data)
    }

    /// A 2560 × 1440 picture, stored turned when `orientation` says so.
    private func artwork(_ orientation: CGImagePropertyOrientation) throws -> Data {
        let size = orientation == .up ? CGSize(width: 2560, height: 1440) : CGSize(width: 1440, height: 2560)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            for step in 0..<16 {
                UIColor(hue: CGFloat(step) / 16, saturation: 0.8, brightness: 0.9, alpha: 1).setFill()
                context.fill(CGRect(x: size.width * CGFloat(step) / 16, y: 0, width: size.width / 16, height: size.height))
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
