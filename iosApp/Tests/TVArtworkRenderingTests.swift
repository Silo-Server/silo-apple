#if os(tvOS)
import SwiftUI
import XCTest
@testable import Silo

@MainActor
final class TVArtworkRenderingTests: XCTestCase {
    func testReusableFadeCompositesTheArtworkPairInBothDirections() throws {
        let cutout = try XCTUnwrap(TVBackdropFade.cachedCutout)
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            func pixels(_ view: some View) throws -> [UInt8] {
                try rgba(view.background(Color.green).environment(\.layoutDirection, direction))
            }
            for hasArtwork in [false, true] {
                let artwork = ZStack {
                    if hasArtwork {
                        Color.red.opacity(0.65)
                        Color.blue.opacity(0.4)
                    }
                }
                .frame(width: 615, height: 378)
                .clipped()
                // ImageRenderer needs an explicit group to mask the pair as
                // one layer. The cached fade must isolate the artwork itself
                // so destination-out never cuts through the wash beneath.
                let live = try pixels(artwork.compositingGroup().mask { TVBackdropArtworkFadeMask() })
                let cached = try pixels(artwork.modifier(TVBackdropFade(cutout: cutout)))
                let fallback = try pixels(artwork.compositingGroup().modifier(TVBackdropFade(cutout: nil)))
                XCTAssertEqual(live.count, cached.count)
                XCTAssertLessThanOrEqual(maximumDifference(live, cached), 3, "\(direction)")
                XCTAssertEqual(live.count, fallback.count)
                XCTAssertEqual(maximumDifference(live, fallback), 0)
            }
        }
    }

    private func maximumDifference(_ a: [UInt8], _ b: [UInt8]) -> Int {
        zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
    }

    private func rgba(_ view: some View, scale: CGFloat = 1) throws -> [UInt8] {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        let image = try XCTUnwrap(renderer.cgImage)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return withExtendedLifetime(context) {
            Array(UnsafeBufferPointer(start: bytes, count: context.bytesPerRow * context.height))
        }
    }
}
#endif
