import SwiftUI
import UIKit
import XCTest
@testable import Silo

/// An error page on screen when the server comes back loads by itself, once,
/// and only if the outage explains its error.
@MainActor
final class RetryAfterOutageTests: XCTestCase {
    enum Spot { case sort, filter, tryAgain }

    @MainActor
    @Observable
    final class Outage {
        var tab = 0
        var path = [Int]()
        var retries = 0
        var focus: Spot?
        let recovery = RecoveryRefresh(rest: {})

        func end() { _ = recovery.serverIsBack(for: 1) }
    }

    private struct Page: View {
        let outage: Outage
        let error: ErrorState
        var retriesAfterOutage = true

        var body: some View {
            ErrorView(state: error, onRetry: { outage.retries += 1 }, retriesAfterOutage: retriesAfterOutage)
                .environment(outage.recovery)
                .environment(AppRouter())
        }
    }

    private static let noAnswer = ErrorState(HTTPError.network(underlying: URLError(.cannotConnectToHost)))
    private let outage = Outage()
    private var window: UIWindow?

    override func setUp() async throws {
        ConnectionMonitor.shared.noteServerResponded()
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    private func show(_ page: some View) async throws {
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: page)
        window.isHidden = false
        window.layoutIfNeeded()
        self.window = window
        try await settle()
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(400)) }

    /// Also when the server is up again but answers 500.
    func testThePageOnScreenRetriesOncePerRecovery() async throws {
        for error in [Self.noAnswer, ErrorState(APIv2Error.httpStatus(500))] {
            let outage = Outage()
            try await show(Page(outage: outage, error: error))
            XCTAssertEqual(outage.retries, 0)

            outage.end()
            try await settle()
            XCTAssertEqual(outage.retries, 1)
            try await Task.sleep(for: .milliseconds(1500))
            XCTAssertEqual(outage.retries, 1, "a retry that fails waits for the next recovery")

            outage.end()
            try await settle()
            XCTAssertEqual(outage.retries, 2)
        }
    }

    func testAnErrorAnOutageDoesNotExplainStays() async throws {
        try await show(Page(outage: outage, error: ErrorState(APIv2Error.httpStatus(404))))
        outage.end()
        try await settle()
        XCTAssertEqual(outage.retries, 0)
    }

    /// A page as it is while its loads fail: each one builds the error anew.
    private struct FailingPage: View {
        let outage: Outage

        var body: some View { Page(outage: outage, error: noAnswer).id(outage.retries) }
    }

    /// The request went out during the outage and failed only after it.
    func testAnErrorRightAfterARecoveryRetriesOnce() async throws {
        outage.end()
        try await show(FailingPage(outage: outage))
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(outage.retries, 1, "a retry that fails waits for the next recovery")

        outage.end()
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(outage.retries, 2)
    }

    /// The audio player does, where a retry starts sound.
    func testAPageCanOptOut() async throws {
        try await show(Page(outage: outage, error: Self.noAnswer, retriesAfterOutage: false))
        outage.end()
        try await settle()
        XCTAssertEqual(outage.retries, 0)
    }

    func testACoveredPageWaitsUntilItIsSeen() async throws {
        for inSearch in [false, true] {
            let outage = Outage(), cover = UIViewController(), name = inSearch ? "search" : "page"
            try await show(inSearch ? AnyView(searchPage(outage)) : AnyView(Page(outage: outage, error: Self.noAnswer)))
            let root = try XCTUnwrap(window?.rootViewController)
            cover.modalPresentationStyle = .overFullScreen
            root.present(cover, animated: false)

            outage.end()
            try await Task.sleep(for: .milliseconds(1500))
            XCTAssertEqual(outage.retries, 0, "nobody sees the \(name)")

            root.dismiss(animated: false)
            try await Task.sleep(for: .milliseconds(1500))
            XCTAssertEqual(outage.retries, 1, name)
        }
    }

    /// A title opens in a sheet, and Search presents its own field.
    func testAPageInFrontInItsOwnSheetRetries() async throws {
        for inSearch in [false, true] {
            let outage = Outage(), root = UIViewController(), window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            let page = UIHostingController(rootView: Page(outage: outage, error: Self.noAnswer))
            window.rootViewController = inSearch ? page : root
            window.isHidden = false
            self.window = window
            page.definesPresentationContext = true
            (inSearch ? page : root).present(inSearch ? UISearchController() : page, animated: false)
            try await settle()

            outage.end()
            try await settle()
            XCTAssertEqual(outage.retries, 1, inSearch ? "search" : "sheet")
            window.isHidden = true
        }
    }

    /// On Apple TV the page is inside its search field's controller.
    private func searchPage(_ outage: Outage) -> some View {
        NavigationStack { Page(outage: outage, error: Self.noAnswer).searchable(text: .constant("river")) }
    }

    func testASearchPageRetries() async throws {
        try await show(searchPage(outage))
        outage.end()
        try await settle()
        XCTAssertEqual(outage.retries, 1)
    }

    #if os(tvOS)
    /// The Watchlist has Sort and Filter above its error, and its Try Again
    /// hands focus to Sort.
    private struct Watchlist: View {
        let outage: Outage
        @FocusState private var focus: Spot?

        var body: some View {
            VStack {
                Button("Sort") {}.focused($focus, equals: .sort)
                Button("Filter") {}.focused($focus, equals: .filter)
                if outage.retries == 0 {
                    ErrorView(state: noAnswer, onRetry: { focus = .sort; outage.retries += 1 },
                              onRetryInPlace: { outage.retries += 1 }, primaryFocusRequest: outage.focus == .tryAgain ? 1 : 0)
                } else {
                    Button("Title") {}
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .onChange(of: outage.focus) { _, spot in if spot != .tryAgain { focus = spot } }
            .environment(outage.recovery)
            .environment(AppRouter())
        }
    }

    func testARetryMovesFocusOnlyFromTheButtonItRemoves() async throws {
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        defer { previousKeyWindow?.makeKeyAndVisible() }
        func focusedRow() throws -> CGFloat { try XCTUnwrap(TVFocusSystemProbe.focusedItemFrame(), "Nothing has focus.").midY }
        for start in [Spot.filter, .tryAgain] {
            let outage = Outage()
            try await show(Watchlist(outage: outage))
            window?.frame = UIScreen.main.bounds
            window?.makeKeyAndVisible()
            outage.focus = .sort
            try await settle()
            let sort = try focusedRow()
            outage.focus = start
            try await settle()
            let before = try focusedRow()
            XCTAssertGreaterThan(before, sort + 1)

            outage.end()
            try await settle()
            XCTAssertEqual(outage.retries, 1)
            XCTAssertEqual(try focusedRow(), start == .filter ? before : sort, accuracy: 1, "started on \(start)")
        }
    }
    #else
    private struct Tabs: View {
        @Bindable var outage: Outage

        var body: some View {
            TabView(selection: $outage.tab) {
                Tab("Page", systemImage: "film", value: 0) { Page(outage: outage, error: noAnswer) }
                Tab("Other", systemImage: "gear", value: 1) { Color.clear }
            }
        }
    }

    /// The Apple TV shell has no `TabView` and builds only the page in front.
    func testAPageInAnotherTabWaitsUntilItIsSeen() async throws {
        try await show(Tabs(outage: outage))
        try await expectARetryOnlyOnceSeen(hide: { outage.tab = 1 }, show: { outage.tab = 0 })
    }
    #endif

    /// The iPhone library and For You keep visited pages mounted.
    private struct Dock: View {
        let outage: Outage

        var body: some View {
            Page(outage: outage, error: noAnswer).environment(\.isPageShown, outage.tab == 0)
        }
    }

    private struct Stack: View {
        @Bindable var outage: Outage

        var body: some View {
            NavigationStack(path: $outage.path) {
                Page(outage: outage, error: noAnswer).navigationDestination(for: Int.self) { _ in Color.clear }
            }
        }
    }

    func testAMountedButHiddenPageWaitsUntilItIsSeen() async throws {
        try await show(Dock(outage: outage))
        try await expectARetryOnlyOnceSeen(hide: { outage.tab = 1 }, show: { outage.tab = 0 })
    }

    func testAPageUnderAnotherWaitsUntilItIsSeen() async throws {
        try await show(Stack(outage: outage))
        try await expectARetryOnlyOnceSeen(hide: { outage.path = [1] }, show: { outage.path = [] })
    }

    private func expectARetryOnlyOnceSeen(hide: () -> Void, show: () -> Void) async throws {
        hide()
        try await Task.sleep(for: .milliseconds(1500))
        outage.end()
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(outage.retries, 0, "nobody sees it")

        show()
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(outage.retries, 1)
    }

    /// Home listens only while it is on screen.
    func testHomeIsToldWithoutTheSocket() async throws {
        let outage = outage
        let home = Task { await HomeWatchStateRealtime.observe { outage.retries += 1 } }
        try await settle()
        HomeWatchStateRealtime.serverIsBack()
        try await settle()
        home.cancel()
        XCTAssertEqual(outage.retries, 1)
    }
}
