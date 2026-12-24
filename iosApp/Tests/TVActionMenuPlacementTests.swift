#if os(tvOS)
import XCTest
@testable import Silo

final class TVActionMenuPlacementTests: XCTestCase {
    private let screen = CGSize(width: 1920, height: 1080)

    private func placement(_ anchor: CGRect, height: CGFloat) -> TVActionMenuPlacement {
        TVActionMenuPlacement(anchor: anchor, panelHeight: height, in: screen)
    }

    func testOpensBesideTheControlLevelWithItsTop() {
        let card = CGRect(x: 80, y: 300, width: 176, height: 264)
        let menu = placement(card, height: 300)
        XCTAssertEqual(menu.x, card.maxX + TVActionMenuPlacement.anchorGap)
        XCTAssertEqual(menu.y, card.minY)
        XCTAssertFalse(menu.opensLeft)
    }

    func testOpensToTheLeftNearTheRightEdge() {
        let card = CGRect(x: 1600, y: 300, width: 176, height: 264)
        let menu = placement(card, height: 300)
        XCTAssertEqual(menu.x + TVActionPopoverMenu.width, card.minX - TVActionMenuPlacement.anchorGap)
        XCTAssertTrue(menu.opensLeft)
    }

    func testMovesUpOnlyFarEnoughToClearTheBottom() {
        let card = CGRect(x: 80, y: 900, width: 176, height: 264)
        let menu = placement(card, height: 400)
        XCTAssertEqual(menu.y + 400, screen.height - TVActionMenuPlacement.screenInset)
    }

    func testAMenuTallerThanTheScreenStartsAtTheTopInset() {
        let menu = placement(CGRect(x: 80, y: 500, width: 176, height: 264), height: 4000)
        XCTAssertEqual(menu.y, TVActionMenuPlacement.screenInset)
        XCTAssertEqual(menu.maxHeight, screen.height - 2 * TVActionMenuPlacement.screenInset)
    }
}
#endif
