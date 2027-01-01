#if os(tvOS)
import SwiftUI
import XCTest
@testable import Silo

/// The standby screen of Silo Control: up over whatever the TV shows, and often
/// just when a phone starts a player.
@MainActor
final class TVAppCoverTests: XCTestCase {
    @Observable
    final class Page {
        var showsDialog = false
        var showsCover = false
        var showsPlayer = false
    }

    private struct PageView: View {
        @Bindable var page: Page
        @FocusState private var focus: Int?

        var body: some View {
            HStack(spacing: 100) {
                ForEach(0..<3) { Button("Card \($0)") {}.focused($focus, equals: $0) }
            }
            .onAppear { focus = 2 }
            .tvFocusCover(isPresented: page.showsDialog) { Button("Dialog") {} }
            .fullScreenCover(isPresented: $page.showsPlayer) { Button("Player") {} }
            .tvAppCover(isPresented: page.showsCover) { Button("Disconnect") {} }
        }
    }

    private func show(_ page: Page) throws -> UIWindow {
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: PageView(page: page))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKeyAndVisible()
        }
        return window
    }

    private func waitUntil(_ what: String, line: UInt = #line, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready(), what, line: line)
    }

    func testItHasTheFocusAndThePageGetsItBackWhereItWas() async throws {
        try await checkFocus(showsDialog: false)
    }

    func testSoDoesAPanelThatIsOpen() async throws {
        try await checkFocus(showsDialog: true)
    }

    private func checkFocus(showsDialog: Bool) async throws {
        let page = Page(), window = try show(page)
        func focusedWindow() -> UIWindow? {
            var place: UIFocusEnvironment? = UIFocusSystem.focusSystem(for: window)?.focusedItem
            while let next = place, !(next is UIWindow) { place = next.parentFocusEnvironment }
            return place as? UIWindow
        }
        try await waitUntil("The page has focus") { focusedWindow() === window }
        if showsDialog {
            page.showsDialog = true
            try await waitUntil("The dialog is up") { window.rootViewController?.presentedViewController != nil }
        }
        try await Task.sleep(for: .milliseconds(500))
        let place = try XCTUnwrap(TVFocusSystemProbe.focusedItemFrame())

        page.showsCover = true
        try await waitUntil("The cover has focus") { focusedWindow().map { $0 !== window } == true }

        page.showsCover = false
        try await waitUntil("It is back where it was") {
            focusedWindow() === window && TVFocusSystemProbe.focusedItemFrame() == place
        }
    }

    /// SwiftUI drops a cover that is asked for while another one of the same
    /// page comes up.
    func testAPlayerOpensHoweverSoonItIsAskedFor() async throws {
        for delay in [0, 1, 2, 4, 6, 8, 10, 12, 20, 40] {
            let page = Page(), window = try show(page)
            try await Task.sleep(for: .milliseconds(60))
            page.showsCover = true
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            page.showsPlayer = true
            try await waitUntil("The player opens \(delay) ms after the cover") {
                window.rootViewController?.presentedViewController != nil
            }
            page.showsCover = false
        }
    }
}
#endif
