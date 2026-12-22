#if os(tvOS)
import Nuke
import SwiftUI
import XCTest
@testable import Silo

@MainActor
final class TVArtworkRenderingTests: XCTestCase {
    func testReusableFadeCompositesTheArtworkPairInBothDirections() throws {
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            XCTAssertNotNil(TVBackdropFade.cachedCutout(for: direction))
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
                let cached = try pixels(artwork.modifier(TVBackdropFade(useCachedCutout: true)))
                let fallback = try pixels(artwork.compositingGroup().modifier(TVBackdropFade(useCachedCutout: false)))
                XCTAssertEqual(live.count, cached.count)
                XCTAssertLessThanOrEqual(maximumDifference(live, cached), 3, "\(direction)")
                XCTAssertEqual(live.count, fallback.count)
                XCTAssertEqual(maximumDifference(live, fallback), 0)
            }
        }
    }

    func testThumbnailShadowKeepsTheRestingOutlineAndFocusAnimation() throws {
        XCTAssertNotNil(TVThumbnailShadow.restingShadow)
        let resting = CardPosterSize.allCases.map { ($0, 0.0) }
        for (size, focus) in resting + [(.standard, 0.5), (.standard, 1.0)] {
            let still = Color.white
                .frame(width: SiloTheme.thumbnailCardWidth * size.scale, height: SiloTheme.thumbnailCardHeight * size.scale)
                .clipShape(RoundedRectangle(cornerRadius: SiloTheme.stillCornerRadius, style: .continuous))
            let live = try rgba(still.shadow(
                color: .black.opacity(0.2 + 0.3 * focus), radius: 8 + 12 * focus, y: 4 + 6 * focus
            ).padding(48), scale: 2)
            let cached = try rgba(still.modifier(TVThumbnailShadow(focus: focus, opaque: true)).padding(48), scale: 2)
            XCTAssertEqual(live.count, cached.count)
            XCTAssertLessThanOrEqual(maximumDifference(live, cached), focus == 0 ? 3 : 0, "\(size), \(focus)")
        }
    }

    func testTransparentArtworkKeepsItsOwnShadow() throws {
        let art = Circle().fill(.white).frame(width: 360, height: 200)
        let live = try rgba(art.shadow(color: .black.opacity(0.2), radius: 8, y: 4).padding(48))
        let rendered = try rgba(art.modifier(TVThumbnailShadow(focus: 0, opaque: false)).padding(48))
        XCTAssertEqual(live.count, rendered.count)
        XCTAssertEqual(maximumDifference(live, rendered), 0)
    }

    func testOnlyOpaqueFullSizeArtworkReportsItsURL() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/\(UUID().uuidString).jpg"))
        let size = CGSize(width: 96, height: 54)
        let request = try XCTUnwrap(PosterImageCache.displayRequest(url: url, pointSize: size, scale: 1))
        defer { ImagePipeline.shared.cache[request] = nil }

        func reportsURL(_ size: CGSize) throws -> Bool {
            let view = AsyncImageView(url: url.absoluteString, targetSize: size)
                .frame(width: size.width, height: size.height)
                .environment(\.displayScale, 1)
                .environment(\.tvArtworkLoadingEnabled, false)
                .overlayPreferenceValue(TVOpaqueArtworkKey.self) { value in
                    value == url.absoluteString ? Color.white : Color.black
                }
            return try rgba(view).first == 255
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        for opaque in [true, false] {
            format.opaque = opaque
            let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in }
            ImagePipeline.shared.cache[request] = ImageContainer(image: image)
            XCTAssertEqual(try reportsURL(size), opaque)
            XCTAssertFalse(try reportsURL(CGSize(width: 384, height: 216)))
        }
        ImagePipeline.shared.cache[request] = nil
        XCTAssertFalse(try reportsURL(size))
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
