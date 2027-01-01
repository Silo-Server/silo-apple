#if os(tvOS)
import UIKit
import XCTest
@testable import Silo

/// Up and Down mean a tap or a hold, and two quick presses of Play/Pause go to
/// the last channel.
@MainActor
final class TVPlayerPressTests: XCTestCase {
    private final class Press: UIPress {
        private let kind: UIPress.PressType
        init(_ kind: UIPress.PressType) { self.kind = kind; super.init() }
        override var type: UIPress.PressType { kind }
    }

    func testAShortPressIsATapAndALongOneIsOnlyAHold() async throws {
        let recognizer = VerticalPressRecognizer(target: nil, action: nil)
        var heard: [String] = []
        recognizer.isActive = true
        recognizer.onBegan = { heard.append("began") }
        recognizer.onTap = { heard.append("tap \($0)") }
        recognizer.onHold = { heard.append("hold \($0)") }
        recognizer.onRelease = { heard.append("release") }

        let down: Set<UIPress> = [Press(.downArrow)]
        recognizer.pressesBegan(down, with: UIPressesEvent())
        try await Task.sleep(for: .seconds(TVVerticalPress.holdThreshold * 0.4))
        recognizer.pressesEnded(down, with: UIPressesEvent())
        XCTAssertEqual(heard, ["began", "tap down"])

        heard = []
        let up: Set<UIPress> = [Press(.upArrow)]
        recognizer.pressesBegan(up, with: UIPressesEvent())
        try await Task.sleep(for: .seconds(TVVerticalPress.holdThreshold * 1.6))
        XCTAssertEqual(heard, ["began", "hold up"])
        recognizer.pressesEnded(up, with: UIPressesEvent())
        XCTAssertEqual(heard, ["began", "hold up", "release"], "Letting go must not press as well")
    }

    func testAHoldEndsWithTheControlsItBeganIn() async throws {
        let recognizer = VerticalPressRecognizer(target: nil, action: nil)
        recognizer.isActive = true
        recognizer.onHold = { _ in XCTFail("The controls are gone") }
        recognizer.pressesBegan([Press(.downArrow)], with: UIPressesEvent())
        recognizer.isActive = false
        try await Task.sleep(for: .seconds(TVVerticalPress.holdThreshold * 1.4))
    }

    func testOnlyTheSecondOfTwoQuickPressesIsADouble() {
        var presses = TVDoublePlayPause()
        XCTAssertFalse(presses.press(at: 10))
        XCTAssertTrue(presses.press(at: 10.3))
        XCTAssertFalse(presses.press(at: 10.5), "A third press starts over")
        XCTAssertFalse(presses.press(at: 11), "Too late for a double")
        presses.forget()
        XCTAssertFalse(presses.press(at: 11.1))
    }

    func testSettingsFlickIgnoresVerticalTravelAndClickDrift() {
        let direction = DirectionalPressGestureUIView.swipeDirection
        XCTAssertEqual(direction(CGPoint(x: -500, y: 60)), .left)
        XCTAssertEqual(direction(CGPoint(x: 500, y: -60)), .right)
        XCTAssertNil(direction(CGPoint(x: 500, y: 300)))
        XCTAssertNil(direction(CGPoint(x: 50, y: 600)))
        XCTAssertNil(direction(CGPoint(x: 40, y: 0)))
    }

    func testOnlyALongVerticalFlickOpensTheControls() {
        XCTAssertTrue(VerticalSwipeObserverUIView.isVertical(CGPoint(x: 60, y: -500)))
        XCTAssertFalse(VerticalSwipeObserverUIView.isVertical(CGPoint(x: 0, y: 40)), "A click moves the finger too")
        XCTAssertFalse(VerticalSwipeObserverUIView.isVertical(CGPoint(x: 600, y: 500)))
    }
}
#endif
