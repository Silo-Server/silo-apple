#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import Silo

/// Where and when the code step gets on screen, with real windows.
@MainActor
final class SecondFactorPresenterTests: XCTestCase {
    private var window: UIWindow!
    private var root: UIViewController!

    override func setUp() async throws {
        let scene = try XCTUnwrap(SiloRemoteScreen.scene)
        let front = scene.keyWindow
        window = try makeTestWindow(frame: scene.screen.bounds)
        root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor [window] in
            window?.rootViewController?.dismiss(animated: false)
            window?.isHidden = true
            front?.makeKey()
        }
    }

    /// The refusal can arrive while the sheet that asked is still closing, or
    /// opening. UIKit then ignores a new one without a word.
    func testTheStepWaitsForASheetThatCloses() async throws {
        for opens in [false, true] {
            let sheet = UIViewController()
            sheet.modalPresentationStyle = .formSheet
            if opens {
                root.present(sheet, animated: true)
            } else {
                await withCheckedContinuation { done in root.present(sheet, animated: false) { done.resume() } }
                sheet.dismiss(animated: true)
            }
            let (asking, step) = ask()
            await expectEventually("the step is on screen") { self.isStepShown }
            step()?.leave()
            let end = await asking.value
            XCTAssertEqual(end, .canceled)
            XCTAssertFalse(isStepShown, "gone before the action goes on")
            await withCheckedContinuation { done in
                guard root.presentedViewController != nil else { return done.resume() }
                root.dismiss(animated: false) { done.resume() }
            }
        }
    }

    /// Two actions ask at once: the second waits its turn.
    func testASecondStepWaitsForTheFirst() async throws {
        let first = ask()
        await expectEventually("the first step") { self.isStepShown }
        let second = ask()
        try await Task.sleep(for: .milliseconds(200))
        first.step()?.leave()
        let end = await first.asking.value
        XCTAssertEqual(end, .canceled)
        await expectEventually("the second step") { self.isStepShown }
        XCTAssertEqual(second.step()?.isOpen, true)
        second.step()?.leave()
        _ = await second.asking.value
    }

    private var isStepShown: Bool {
        guard let top = window.windowScene?.topViewController, top !== root, !top.isBeingPresented else { return false }
        return top is UIHostingController<SecondFactorSheet> && top.viewIfLoaded?.window != nil
    }

    private func ask() -> (asking: Task<SecondFactorError?, Never>, step: () -> SecondFactorStep?) {
        var shown: SecondFactorStep?
        let live = SecondFactorGuard { step in
            shown = step
            return await SecondFactorGuard.live.show(step)
        }
        let asking = Task { () -> SecondFactorError? in
            do {
                try await live.run(for: SecondFactorOwner(), subject: "laura", verify: { _ in }) {
                    throw APIv2Error.recentSecondFactorRequired
                }
                return nil
            } catch { return error as? SecondFactorError }
        }
        return (asking, { shown })
    }
}
#elseif os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import Silo

/// The code step on the Mac, in a window as SwiftUI makes them: with a hosting
/// view and no content view controller.
@MainActor
final class SecondFactorPresenterTests: XCTestCase {
    private var window: NSWindow!

    override func setUp() async throws {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Text(verbatim: "Settings"))
        window.orderFront(nil)
        addTeardownBlock { @MainActor [window] in window?.close() }
    }

    func testTheStepOpensOnAWindowWithoutAController() async throws {
        XCTAssertNil(window.contentViewController)
        try await expectStep(on: window)
    }

    /// The Connect sheet stays open under the step.
    func testTheStepOpensOverASheet() async throws {
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled],
                             backing: .buffered, defer: false)
        window.beginSheet(sheet) { _ in }
        try await expectStep(on: sheet)
        window.endSheet(sheet)
    }

    /// A closed window has nobody to ask.
    func testAClosedWindowAsksNobody() async {
        window.close()
        let step = makeStep()
        guard case .notShown = await SecondFactorGuard.live.show(step) else { return XCTFail("shown") }
    }

    private func expectStep(on parent: NSWindow) async throws {
        let step = makeStep()
        let asking = Task { await SecondFactorGuard.live.show(step) }
        await expectEventually("the step is attached") { parent.attachedSheet?.isVisible == true }
        step.leave()
        guard case .left = await asking.value else { return XCTFail("not left") }
        await expectEventually("the step is gone") { parent.attachedSheet == nil }
    }

    private func makeStep() -> SecondFactorStep {
        let step = SecondFactorStep(subject: "laura", methods: [.totp]) { _, _ in }
        step.place = window
        return step
    }
}
#endif
