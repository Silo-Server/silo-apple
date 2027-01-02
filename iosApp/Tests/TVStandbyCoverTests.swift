#if os(tvOS)
import SwiftUI
import XCTest
@testable import Silo

/// The standby screen of Silo Control has the focus over whatever page is open,
/// and a phone's player has it as soon as it is up.
@MainActor
final class TVStandbyCoverTests: XCTestCase {
    @MainActor @Observable
    final class Shell {
        let router = AppRouter()
        var showsStandby = false
        var showsChannel = false
        var showsDialog = false
        var isCoverUp = false
        var isFilmUp = false
        var isPlayerDue: Bool { router.presentedPlayer != nil || showsChannel }
        /// The card that has the focus.
        var card: Int?
    }

    private struct ShellView: View {
        @Bindable var shell: Shell
        @FocusState private var card: Int?
        @State private var channel = false

        var body: some View {
            ZStack {
                HStack(spacing: 100) {
                    ForEach(0..<3) { Button("Card \($0)") {}.focused($card, equals: $0) }
                }
                .tvFocusCover(isPresented: shell.showsDialog) { Button("Dialog") {} }
                if shell.showsStandby { Standby(isPicture: true) }
            }
            .onAppear { card = 2 }
            .onChange(of: card) { shell.card = card }
            .modifier(TVStandbyCover(
                isWanted: shell.showsStandby && !shell.isPlayerDue, isUp: $shell.isCoverUp
            ) { Standby() })
            .modifier(TVLibraryPlayerPresentation(router: shell.router, waits: shell.isCoverUp, isUp: $shell.isFilmUp) { _ in
                player
            })
            .fullScreenCover(isPresented: $channel) { player }
            .onChange(of: shell.showsChannel && !shell.isCoverUp) { _, isUp in
                withTransaction(.forCover(atOnce: true)) { channel = isUp }
            }
        }

        private var player: some View {
            Button("Player") {}
        }
    }

    private struct Standby: View {
        var isPicture = false
        @FocusState private var isFocused: Bool

        var body: some View {
            ZStack {
                Color.black.ignoresSafeArea()
                Button("Disconnect") {}.focused($isFocused)
            }
            .onAppear { if !isPicture { isFocused = true } }
            .allowsHitTesting(!isPicture)
        }
    }

    private enum Kind: CaseIterable { case film, slidingFilm, channel }

    private func show(_ shell: Shell) throws -> UIWindow {
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: ShellView(shell: shell))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            self.remove(window)
            previousKeyWindow?.makeKeyAndVisible()
        }
        return window
    }

    /// Before another one comes up: tvOS can give any window on screen the focus.
    private func remove(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private func waitUntil(_ what: String, line: UInt = #line, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(ready(), what, line: line)
    }

    private func hasFocus(_ controller: UIViewController?, in window: UIWindow) -> Bool {
        var place: UIFocusEnvironment? = UIFocusSystem.focusSystem(for: window)?.focusedItem
        while let next = place, next !== controller { place = next.parentFocusEnvironment }
        return place != nil
    }

    private func standby(in window: UIWindow) -> TVOverlayHostingController<AnyView>? {
        (window.rootViewController?.presentedViewController as? TVOverlayHostingController<AnyView>).flatMap { $0.givesWay ? $0 : nil }
    }

    private func player(in window: UIWindow) -> UIViewController? {
        window.rootViewController?.presentedViewController.flatMap { $0 is TVOverlayHostingController<AnyView> ? nil : $0 }
    }

    // MARK: Players

    /// SwiftUI drops a player that is asked for while another cover comes or goes.
    func testAPhonesPlayerHasTheFocus() async throws {
        for kind in Kind.allCases {
            for delay in [0, 2, 6, 12, 40] {
                try await play(kind, after: delay, together: false)
                try await play(kind, after: delay, together: true)
            }
        }
    }

    /// Standby, player, standby, page, and that twice.
    private func play(_ kind: Kind, after delay: Int, together: Bool, line: UInt = #line) async throws {
        let shell = Shell(), window = try show(shell)
        let name = "\(kind) \(delay) ms after the standby screen\(together ? ", which goes" : "")"
        try await waitUntil("The page has the focus, \(name)", line: line) { shell.card == 2 }
        for time in 1...2 {
            shell.showsStandby = true
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            if kind == .channel {
                shell.showsChannel = true
            } else {
                shell.router.presentPlayer(contentId: "film", isPhoneLaunch: kind == .film)
            }
            if together { shell.showsStandby = false }
            try await waitUntil("Player \(time) has the focus, \(name)", line: line) { self.hasFocus(self.player(in: window), in: window) }

            shell.showsStandby = true
            shell.router.presentedPlayer = nil
            shell.showsChannel = false
            try await waitUntil("The standby screen has it after player \(time), \(name)", line: line) {
                self.hasFocus(self.standby(in: window), in: window)
            }
            shell.showsStandby = false
            try await waitUntil("The page has it back \(time), \(name)", line: line) {
                window.rootViewController?.presentedViewController == nil && shell.card == 2 && self.hasFocus(window.rootViewController, in: window)
            }
        }
        remove(window)
    }

    /// A flag that stayed up would keep every player away.
    func testItNeverKeepsAPlayerAway() async throws {
        for delay in [0, 1, 6, 20] {
            for toggles in 1...4 {
                let shell = Shell(), window = try show(shell)
                try await waitUntil("The page has the focus") { shell.card == 2 }
                for _ in 0..<toggles {
                    shell.showsStandby.toggle()
                    if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                }
                shell.router.presentPlayer(contentId: "film", isPhoneLaunch: true)
                try await waitUntil("The film is up after \(toggles) changes, \(delay) ms apart") { self.hasFocus(self.player(in: window), in: window) }
                XCTAssertFalse(shell.isCoverUp)
                remove(window)
            }
        }
    }

    /// SwiftUI closes whatever is up for a system dialog.
    func testNorDoesOneThatSomethingElseCloses() async throws {
        for asks in [false, true] {
            for delay in [0, 1, 6, 20, 100] {
                let shell = Shell(), window = try show(shell)
                try await waitUntil("The page has the focus") { shell.card == 2 }
                shell.showsStandby = true
                try await waitUntil("The standby screen has the focus") { self.hasFocus(self.standby(in: window), in: window) }

                if asks { shell.router.presentPlayer(contentId: "film", isPhoneLaunch: true) }
                window.rootViewController?.dismiss(animated: false)
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                if !asks { shell.router.presentPlayer(contentId: "film", isPhoneLaunch: true) }

                try await waitUntil("The film is up, asked for \(asks ? "before" : "\(delay) ms after")") {
                    self.hasFocus(self.player(in: window), in: window)
                }
                XCTAssertFalse(shell.isCoverUp)
                remove(window)
            }
        }
    }

    // MARK: The page

    func testItHasTheFocusAndIsNotInTheWayOfAPlayer() async throws {
        let shell = Shell(), window = try show(shell)
        try await waitUntil("The page has the focus") { shell.card == 2 }
        shell.showsStandby = true
        try await waitUntil("The standby screen has the focus") { self.hasFocus(self.standby(in: window), in: window) }
        XCTAssertFalse(SiloRemoteScreen().isCovered(nil, true))

        SiloRemoteScreen().uncover(nil)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(hasFocus(standby(in: window), in: window))

        shell.showsStandby = false
        try await waitUntil("The page has it back") { shell.card == 2 && self.hasFocus(window.rootViewController, in: window) }
    }

    /// The viewer sees the page's dialog and closes it, and then the standby screen has the focus.
    func testADialogOfThePageStays() async throws {
        let shell = Shell(), window = try show(shell)
        try await waitUntil("The page has the focus") { shell.card == 2 }
        shell.showsDialog = true
        try await waitUntil("The dialog has the focus") {
            self.hasFocus(window.rootViewController?.presentedViewController, in: window)
        }
        let dialog = window.rootViewController?.presentedViewController
        shell.showsStandby = true
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(hasFocus(dialog, in: window))
        XCTAssertTrue(SiloRemoteScreen().isCovered(nil, true))

        shell.showsDialog = false
        try await waitUntil("The standby screen has the focus") { self.hasFocus(self.standby(in: window), in: window) }
    }
}
#endif
