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

    private func wait(until condition: () -> Bool) async {
        for _ in 0..<100 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
#endif
