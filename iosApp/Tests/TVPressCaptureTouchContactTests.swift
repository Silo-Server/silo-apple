#if os(tvOS)
import UIKit
import XCTest
@testable import Silo

/// The timeline preview shows while a thumb rests on the Siri Remote clickpad
/// and hides once the capture view reports the contact ended. SwiftUI removes
/// the capture view mid-touch (Up Next, item changes, the HUD), so the view
/// must end the contact itself when it leaves the window.
@MainActor
final class TVPressCaptureTouchContactTests: XCTestCase {
    private final class IndirectTouch: UITouch {
        override var type: UITouch.TouchType { .indirect }
    }

    private var window: UIWindow!
    private var view: PressCaptureUIView!
    private var began = 0
    private var ended = 0
    private var cancelled = 0

    override func setUpWithError() throws {
        try super.setUpWithError()
        window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        view = PressCaptureUIView(frame: window.bounds)
        view.onTouchSurfaceContactBegan = { [unowned self] in began += 1 }
        view.onTouchSurfaceContactEnded = { [unowned self] in ended += 1 }
        view.onTouchSurfaceContactCancelled = { [unowned self] in cancelled += 1 }
        window.addSubview(view)
    }

    override func tearDown() {
        view?.removeFromSuperview()
        view = nil
        window = nil
        super.tearDown()
    }

    private final class DownPress: UIPress {
        override var type: UIPress.PressType { .downArrow }
    }

    /// Controls opened by a hold must wait for the button to come up.
    func testAHeldArrowTellsWhenItComesUp() async throws {
        var heard: [String] = []
        view.onArrowTap = { heard.append("tap \($0)") }
        view.onArrowHoldBegin = { heard.append("hold \($0)") }
        view.onArrowHoldEnd = { heard.append("end \($0)") }
        let press: Set<UIPress> = [DownPress()]
        view.pressesBegan(press, with: nil)
        try await Task.sleep(for: .seconds(TVVerticalPress.holdThreshold * 1.6))
        XCTAssertEqual(heard, ["hold down"])
        view.pressesEnded(press, with: nil)
        XCTAssertEqual(heard, ["hold down", "end down"])
    }

    private func rest() async throws { try await Task.sleep(for: .seconds(TVPlayerMetrics.touchRests + 0.2)) }

    func testABrushOfTheRemoteReportsNothing() async throws {
        let touch = IndirectTouch()
        view.touchesBegan([touch], with: nil)
        view.touchesEnded([touch], with: nil)
        try await rest()
        XCTAssertEqual([began, ended, cancelled], [0, 0, 0])
    }

    func testLeavingTheWindowMidTouchCancelsTheContactOnce() async throws {
        let touch = IndirectTouch()
        view.touchesBegan([touch], with: nil)
        XCTAssertEqual(began, 0, "The finger has to rest first")
        try await rest()
        XCTAssertEqual(began, 1)

        view.removeFromSuperview()
        XCTAssertEqual(cancelled, 1)

        // A lift that still reaches the removed view must not report again.
        view.touchesEnded([touch], with: nil)
        XCTAssertEqual(ended, 0)
        XCTAssertEqual(cancelled, 1)
    }

    func testLiftInTheWindowEndsTheContactAndLeavingLaterReportsNothing() async throws {
        let touch = IndirectTouch()
        view.touchesBegan([touch], with: nil)
        try await rest()
        view.touchesEnded([touch], with: nil)
        XCTAssertEqual(ended, 1)

        view.removeFromSuperview()
        XCTAssertEqual(cancelled, 0)
    }

    private final class ArrowPress: UIPress {
        private let pressType: UIPress.PressType
        init(pressType: UIPress.PressType) {
            self.pressType = pressType
            super.init()
        }
        override var type: UIPress.PressType { pressType }
    }

    func testCancelledArrowPressDoesNotEmitTap() {
        var taps: [TVPressCaptureView.ArrowDirection] = []
        var holds: [TVPressCaptureView.ArrowDirection] = []
        view.onArrowTap = { taps.append($0) }
        view.onArrowHoldBegin = { holds.append($0) }

        let right = ArrowPress(pressType: .rightArrow)
        view.pressesBegan([right], with: nil)
        view.pressesCancelled([right], with: nil)

        XCTAssertTrue(taps.isEmpty)
        XCTAssertTrue(holds.isEmpty)
    }

    func testLeavingWindowCancelsPendingArrowHoldTimer() {
        let holdFired = expectation(description: "hold should not fire")
        holdFired.isInverted = true
        view.onArrowHoldBegin = { _ in holdFired.fulfill() }

        let right = ArrowPress(pressType: .rightArrow)
        view.pressesBegan([right], with: nil)
        view.removeFromSuperview()

        wait(for: [holdFired], timeout: 0.45)
    }
}
#endif
