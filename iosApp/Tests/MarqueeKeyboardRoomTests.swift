#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

@MainActor
final class MarqueeKeyboardRoomTests: XCTestCase {
    /// On an iPad on its side the keyboard covers 402 of 714 points. A page
    /// that asks for more than the 312 left moves the heights the keyboard is
    /// measured from, and Silo never finishes laying it out. The same holds
    /// for any screen, however little the keyboard leaves.
    func testAPageNeverAsksForMoreThanTheKeyboardLeaves() {
        for keyboard in stride(from: 0, through: 500, by: 100) + [402] {
            let page = UIHostingController(rootView: Color.clear.marqueeKeyboardRoom(CGFloat(keyboard)))
            for left in [0, 40, 312, 714] {
                let offered = CGSize(width: 1180, height: left)
                XCTAssertEqual(page.sizeThatFits(in: offered), offered, "keyboard \(keyboard), left \(left)")
            }
        }
    }
}
#endif
