#if os(tvOS)
import SwiftUI
import XCTest
@testable import Silo

@MainActor
final class TVFocusCoverTests: XCTestCase {
    @Observable
    final class Page {
        var showsPanel = true
    }

    private struct PageView: View {
        let page: Page

        var body: some View {
            if page.showsPanel {
                Color.clear.tvFocusCover(isPresented: true) {
                    Button("Dialog") {}.tvFocusCover(isPresented: true) {
                        Button("Picker") {}
                    }
                }
            }
        }
    }

    /// Up Next closes the player panel while a picker is open over its dialog.
    func testRemovingTheOwnerClosesADialogWithAPickerOverIt() async throws {
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        let page = Page()
        let root = UIHostingController(rootView: PageView(page: page))
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKeyAndVisible()
        }

        await wait { root.presentedViewController?.presentedViewController != nil }
        XCTAssertNotNil(root.presentedViewController?.presentedViewController, "The picker never opened.")

        page.showsPanel = false
        await wait { root.presentedViewController == nil }
        XCTAssertNil(root.presentedViewController)
    }

    /// A link can open a page while a dialog is up on the one below.
    func testADialogHidesWhileAnotherPageCoversItsOwn() async throws {
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        var dismissals = 0
        let page = UIHostingController(rootView: Color.clear.tvFocusCover(
            isPresented: true, onDismiss: { dismissals += 1 }
        ) {
            Button("Dialog") {}
        })
        let navigation = UINavigationController(rootViewController: page)
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKeyAndVisible()
        }

        await wait { navigation.presentedViewController != nil }
        XCTAssertNotNil(navigation.presentedViewController, "The dialog never opened.")

        navigation.pushViewController(UIViewController(), animated: false)
        await wait { navigation.presentedViewController == nil }
        XCTAssertNil(navigation.presentedViewController)

        navigation.popViewController(animated: false)
        await wait { navigation.presentedViewController != nil }
        XCTAssertNotNil(navigation.presentedViewController)
        XCTAssertEqual(dismissals, 0)
    }

    /// SwiftUI closes the dialog itself before it presents an alert or the
    /// player. It used to count as still open, so its button did nothing.
    func testADialogClosedForAnotherOneShowsAgain() async throws {
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        let root = UIHostingController(rootView: Color.clear.tvFocusCover(isPresented: true) {
            Button("Dialog") {}
        })
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKeyAndVisible()
        }

        await wait { root.presentedViewController != nil }
        let first = try XCTUnwrap(root.presentedViewController, "The dialog never opened.")

        root.dismiss(animated: false)
        await wait { root.presentedViewController != nil && root.presentedViewController !== first }
        XCTAssertNotNil(root.presentedViewController)
        XCTAssertFalse(root.presentedViewController === first)
    }

    /// A long-press menu is drawn in the window first and presented on the
    /// release. Leaving the window in between must not look like a close.
    func testDrawingAnOverlayFirstDoesNotCountAsClosing() async throws {
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        let root = UIViewController()
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKeyAndVisible()
        }

        var closes = 0
        let overlay = TVOverlayHostingController(rootView: Button("Menu") {})
        overlay.onClosed = { closes += 1 }
        window.addSubview(overlay.view)
        try await Task.sleep(for: .milliseconds(100))
        overlay.view.removeFromSuperview()
        root.present(overlay, animated: false)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(closes, 0)

        root.dismiss(animated: false)
        await wait { closes > 0 }
        XCTAssertEqual(closes, 1)
    }

    @Observable
    final class DialogPage {
        var showsDialog = true
        var showsPlayer = false
        var dismissals = 0
    }

    private struct DialogPageView: View {
        @Bindable var page: DialogPage

        var body: some View {
            Button("Open") {}
                .tvFocusCover(isPresented: page.showsDialog, onDismiss: { page.dismissals += 1 }) {
                    Button("Dialog") {}
                }
                .fullScreenCover(isPresented: $page.showsPlayer) { Button("Player") {} }
        }
    }

    /// Watch Party opens its End confirmation from `onDismiss`, so the choice
    /// must arrive even when the player has hidden the options.
    func testClosingADialogHiddenByThePlayerStillReportsIt() async throws {
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        let page = DialogPage()
        let root = UIHostingController(rootView: DialogPageView(page: page))
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKeyAndVisible()
        }
        func isPlayer(_ controller: UIViewController?) -> Bool {
            controller.map { !($0 is TVOverlayHostingController<AnyView>) } ?? false
        }

        await wait { root.presentedViewController?.isBeingPresented == false }
        page.showsPlayer = true
        await wait { isPlayer(root.presentedViewController) }
        XCTAssertTrue(isPlayer(root.presentedViewController), "The player never opened.")
        XCTAssertEqual(page.dismissals, 0)

        page.showsDialog = false
        await wait { page.dismissals > 0 }
        XCTAssertEqual(page.dismissals, 1)
        XCTAssertTrue(isPlayer(root.presentedViewController), "The player closed.")
    }

    /// Playback can start from another device while a dialog is open.
    func testThePlayerOpensOverADialogWhichThenReturns() async throws {
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        let page = DialogPage()
        let root = UIHostingController(rootView: DialogPageView(page: page))
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKeyAndVisible()
        }
        func isDialog(_ controller: UIViewController?) -> Bool {
            controller is TVOverlayHostingController<AnyView>
        }

        await wait { isDialog(root.presentedViewController) }
        XCTAssertTrue(isDialog(root.presentedViewController), "The dialog never opened.")
        // SwiftUI drops a cover asked for while another is still going up.
        await wait { root.presentedViewController?.isBeingPresented == false }

        page.showsPlayer = true
        await wait { root.presentedViewController.map { !isDialog($0) } ?? false }
        XCTAssertNotNil(root.presentedViewController)
        XCTAssertFalse(isDialog(root.presentedViewController), "The player never opened.")

        page.showsPlayer = false
        await wait { isDialog(root.presentedViewController) }
        XCTAssertTrue(isDialog(root.presentedViewController), "The dialog never came back.")
        XCTAssertEqual(page.dismissals, 0)
    }

    private func wait(until condition: () -> Bool) async {
        for _ in 0..<100 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
#endif
