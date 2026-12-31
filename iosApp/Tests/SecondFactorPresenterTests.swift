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

    /// What the step is for can end while it opens (the TV went away), or
    /// while something lies over it. The step goes, and the sheet below stays.
    func testTheStepClosesWhileItOpensAndUnderAnotherSheet() async throws {
        let below = UIViewController()
        await withCheckedContinuation { done in root.present(below, animated: false) { done.resume() } }
        for covered in [false, true] {
            let (asking, step) = ask()
            var end: SecondFactorError?
            Task { end = await asking.value }
            if covered {
                await expectEventually("the step is on screen") { self.isStepShown }
                let over = UIViewController()
                await withCheckedContinuation { done in
                    below.presentedViewController?.present(over, animated: false) { done.resume() }
                }
            } else {
                await expectEventually("the step opens") { below.presentedViewController?.isBeingPresented == true }
            }
            step()?.leave()
            await expectEventually("the action goes on (covered: \(covered))") { end != nil }
            XCTAssertEqual(end, .canceled)
            XCTAssertNil(below.presentedViewController, "covered: \(covered)")
            XCTAssertTrue(root.presentedViewController === below)
            await withCheckedContinuation { done in
                guard below.presentedViewController != nil else { return done.resume() }
                below.dismiss(animated: false) { done.resume() }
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
        try XCTSkipIf(NSScreen.screens.isEmpty, "without a login screen a window doesn't name its sheet")
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled],
                             backing: .buffered, defer: false)
        window.beginSheet(sheet) { _ in }
        try await expectStep(on: sheet)
        window.endSheet(sheet)
    }

    /// Disconnect in a dialog starts its action while the dialog closes: it
    /// is on no window any more, and still the key one.
    func testAClosingDialogIsNotTheWindowInFront() async throws {
        let alert = NSAlert()
        alert.addButton(withTitle: "Disconnect")
        var inFront: NSWindow?
        alert.beginSheetModal(for: window) { [window] _ in
            XCTAssertNil(alert.window.sheetParent)
            FrontWindows.with(key: alert.window, main: window) { inFront = NSWindow.inFront }
        }
        alert.buttons[0].performClick(nil)
        await expectEventually("the dialog ended") { inFront != nil }
        XCTAssertTrue(inFront === window)
        XCTAssertFalse(alert.window.canBecomeMain)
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
        // `attachedSheet` stays nil without a login screen.
        func sheet() -> NSWindow? { NSApp.windows.first { $0.sheetParent === parent && $0.isVisible } }
        await expectEventually("the step is attached") { sheet() != nil }
        step.leave()
        guard case .left = await asking.value else { return XCTFail("not left") }
        await expectEventually("the step is gone") { sheet() == nil }
    }

    private func makeStep() -> SecondFactorStep {
        let step = SecondFactorStep(subject: "laura", methods: [.totp]) { _, _ in }
        step.place = window
        return step
    }
}

/// A test host in the background has no key and no main window, so this says
/// which ones AppKit would name.
@MainActor
private enum FrontWindows {
    static func with(key: NSWindow, main: NSWindow?, _ body: () -> Void) {
        let app: AnyClass = type(of: NSApp)
        let restore = [(#selector(getter: NSApplication.keyWindow), key), (#selector(getter: NSApplication.mainWindow), main)]
            .compactMap { getter, window -> (Method, IMP)? in
                guard let method = class_getInstanceMethod(app, getter) else { return nil }
                let answer: @convention(block) (AnyObject) -> NSWindow? = { _ in window }
                return (method, method_setImplementation(method, imp_implementationWithBlock(answer)))
            }
        body()
        for (method, original) in restore { method_setImplementation(method, original) }
    }
}
#endif
