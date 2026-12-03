#if canImport(UIKit)
import UIKit
import XCTest
@testable import Silo

final class NowPlayingArtworkTests: XCTestCase {
    private func cover(_ pixels: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: pixels, height: pixels), format: format).image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        }
    }

    func testCoverIsDrawnAtTheRequestedSizeForSharpScreens() {
        let artwork = SizedNowPlayingArtwork.artwork(for: cover(1280))
        let small = artwork.image(at: CGSize(width: 100, height: 100))
        XCTAssertEqual(small?.size.width, 300, "3x the requested points")
        XCTAssertTrue(artwork.image(at: CGSize(width: 100, height: 100)) === small, "each size is drawn once")
    }

    func testCoverIsNeverScaledUp() {
        let original = cover(400)
        let artwork = SizedNowPlayingArtwork.artwork(for: original)
        XCTAssertTrue(artwork.image(at: CGSize(width: 300, height: 300)) === original)
    }
}
#endif
