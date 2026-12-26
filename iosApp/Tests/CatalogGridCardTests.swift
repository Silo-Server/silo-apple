import SwiftUI
import XCTest
@testable import Silo

#if os(iOS)
@MainActor
final class CatalogGridCardTests: XCTestCase {
    private static func title(_ position: Int, state: String = #""played":false"#) -> BrowseItem {
        let json = """
        {"content_id":"movie:t\(position)","type":"movie","title":"Title \(position)","year":1999,
         "user_state":{"is_favorite":false,"in_watchlist":false,\(state)}}
        """
        return try! HTTPClient.makeJSONDecoder().decode(BrowseItem.self, from: Data(json.utf8))
    }

    // MARK: - Cost of a change in a long grid

    @Observable
    final class Titles {
        var items: [BrowseItem]
        @ObservationIgnored var cardsBuilt = 0
        /// The list a page last brought its card states in step with.
        @ObservationIgnored var updatedFor: [BrowseItem] = []

        init(_ items: [BrowseItem]) { self.items = items }
    }

    private struct LongGrid: View {
        let titles: Titles
        @State private var states = MediaCardStates()

        var body: some View {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 3), spacing: 12) {
                    ForEach(titles.items) { item in
                        let _ = (titles.cardsBuilt += 1)
                        CatalogGridCard(item: item, widthOverride: 110, onItemTap: { _ in }, states: states)
                            .frame(maxWidth: .infinity)
                    }
                }
                .updatesMediaCardStates(states, for: titles.items)
            }
        }
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        (view as? UIScrollView) ?? view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    /// A lazy grid can only skip the cards above the screen while each card is
    /// one view by its type. Otherwise every change of the grid builds them all.
    func testAPageArrivingAtTheEndOfALongGridBuildsOnlyTheCardsNearby() async throws {
        let titles = Titles((0..<600).map { Self.title($0) })
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = UIHostingController(
            rootView: LongGrid(titles: titles).environment(AppRouter()).environmentObject(OverlayPrefsStore())
        )
        window.isHidden = false
        defer { window.isHidden = true }

        var found: UIScrollView?
        try await waitUntil("the grid", timeout: .seconds(20)) {
            window.layoutIfNeeded()
            found = scrollView(in: window)
            return (found?.contentSize.height ?? 0) > 10_000
        }
        let scroll = try XCTUnwrap(found)
        // The height settles as the grid meets the last rows.
        var height: CGFloat = 0
        try await waitUntil("the end of the grid", timeout: .seconds(20)) {
            defer { height = scroll.contentSize.height }
            let end = scroll.contentSize.height - scroll.bounds.height
            if height == scroll.contentSize.height, scroll.contentOffset.y >= end - 1 { return true }
            scroll.contentOffset.y = end
            window.layoutIfNeeded()
            return false
        }

        titles.cardsBuilt = 0
        titles.items += (600..<660).map { Self.title($0) }
        try await waitUntil("the page", timeout: .seconds(20)) {
            window.layoutIfNeeded()
            return scroll.contentSize.height > height
        }

        XCTAssertGreaterThan(titles.cardsBuilt, 0)
        XCTAssertLessThan(titles.cardsBuilt, 300, "the grid built the cards above the screen again")
    }

    // MARK: - State of a card that is dropped and built again

    /// Server writes that wait until the test answers them.
    @MainActor
    private final class Server {
        private var waiting: [CheckedContinuation<PersonalStateOutcome, Never>] = []
        var isAsked: Bool { !waiting.isEmpty }

        func answer(_ outcome: PersonalStateOutcome) {
            guard !waiting.isEmpty else { return XCTFail("no write is waiting for an answer") }
            waiting.removeFirst().resume(returning: outcome)
        }

        var writes: MediaCardPersonalState.Writes {
            let ask: @MainActor () async -> PersonalStateOutcome = {
                await withCheckedContinuation { self.waiting.append($0) }
            }
            return .init(watched: { _, _, _ in await ask() }, favorite: { _, _, _ in await ask() },
                         watchlist: { _, _, _ in await ask() }, notInterested: { _, _ in await ask() })
        }
    }

    /// The menu of the card a grid would build for `item` now.
    private func menu(_ item: BrowseItem, _ states: MediaCardStates) -> MediaStateMenuItems {
        states.state(for: item).personal.menuItems(
            contentId: item.contentId, userState: item.userState, mediaType: item.type, allowsWatched: true
        )!
    }

    /// Whether a card built now draws the green watched check in its top right corner.
    private func drawsWatchedCheck(_ item: BrowseItem, _ states: MediaCardStates? = nil) throws -> Bool {
        let card = CatalogGridCard(item: item, widthOverride: 110, onItemTap: { _ in }, states: states)
            .environment(AppRouter())
            .environmentObject(OverlayPrefsStore())
        let image = try XCTUnwrap(ImageRenderer(content: card).cgImage)
        let corner = try XCTUnwrap(image.cropping(to: CGRect(x: image.width - 40, y: 0, width: 40, height: 40)))
        var pixels = [UInt8](repeating: 0, count: 40 * 40 * 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 160,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(corner, in: CGRect(x: 0, y: 0, width: 40, height: 40))
        let green = stride(from: 0, to: pixels.count, by: 4).filter { Int(pixels[$0 + 1]) - Int(pixels[$0]) > 80 }
        return green.count > 20
    }

    func testACardBuiltAgainShowsAChangeStillBeingSaved() async throws {
        let server = Server(), states = MediaCardStates(writes: server.writes), item = Self.title(1)
        XCTAssertFalse(try drawsWatchedCheck(item))
        XCTAssertTrue(try drawsWatchedCheck(Self.title(1, state: #""played":true"#)))

        menu(item, states).onToggleWatched?()
        try await waitUntil("the write") { server.isAsked }
        XCTAssertTrue(try drawsWatchedCheck(item, states))

        server.answer(.applied)
        try await waitUntil("the answer") { !menu(item, states).isUpdating }
        XCTAssertTrue(try drawsWatchedCheck(item, states))
        XCTAssertFalse(try drawsWatchedCheck(Self.title(2), states), "a change belongs to one title")
    }

    @Observable
    final class Slot {
        var showsCards = true
        @ObservationIgnored var cardsOnPage = 0
    }

    private struct SlotView: View {
        let slot: Slot
        let item: BrowseItem
        let states: MediaCardStates

        var body: some View {
            if slot.showsCards {
                CatalogGridCard(item: item, widthOverride: 110, onItemTap: { _ in }, states: states)
                    .onAppear { slot.cardsOnPage += 1 }
                    .onDisappear { slot.cardsOnPage -= 1 }
            }
        }
    }

    private func heldChange(_ item: BrowseItem) -> PersonalStateHeldChange {
        PersonalStateHeldChange(
            id: UUID(),
            owner: CapturedOrdinaryRequestAuth(
                account: RefreshAccountIdentity(serverId: "server", serverURL: "https://silo.example", credentialGenerationID: UUID()),
                credentialOwner: .persistentServer(serverId: "server"),
                accessToken: "token", profileId: nil, profileToken: nil
            ),
            target: .watched, contentId: item.contentId, included: true
        )
    }

    /// A failed change, and one the server never confirmed, which the viewer can discard.
    func testAnUnsavedChangeWhoseCardWasDroppedIsShownOnTheCardsReturn() async throws {
        let item = Self.title(1)
        for (outcome, buttons) in [
            (PersonalStateOutcome.failed(nil), ["OK"]),
            (.held(heldChange(item)), ["Discard Held Change", "OK"]),
        ] {
            let server = Server(), states = MediaCardStates(writes: server.writes), slot = Slot()
            let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
            let page = UIHostingController(rootView: SlotView(slot: slot, item: item, states: states)
                .environment(AppRouter()).environmentObject(OverlayPrefsStore()))
            window.rootViewController = page
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            try await waitUntil("the card", timeout: .seconds(20)) { slot.cardsOnPage == 1 }

            menu(item, states).onToggleWatched?()
            try await waitUntil("the write") { server.isAsked }
            slot.showsCards = false
            try await waitUntil("the card to go", timeout: .seconds(20)) { slot.cardsOnPage == 0 }
            server.answer(outcome)
            try await waitUntil("the answer") { !menu(item, states).isUpdating }
            XCTAssertFalse(try drawsWatchedCheck(item, states), "the change wasn't saved")
            XCTAssertNil(page.presentedViewController)

            slot.showsCards = true
            try await waitUntil("the alert", timeout: .seconds(20)) { page.presentedViewController is UIAlertController }
            let alert = page.presentedViewController as? UIAlertController
            XCTAssertEqual(Set(alert?.actions.compactMap(\.title) ?? []), Set(buttons))
        }
    }

    func testTwoChangesAcrossADroppedCardBothStay() async throws {
        let server = Server(), states = MediaCardStates(writes: server.writes), item = Self.title(1)
        menu(item, states).onToggleFavorite?()
        try await waitUntil("the first write") { server.isAsked }

        // The card built again knows that a change is being saved, so its menu waits.
        XCTAssertTrue(menu(item, states).isUpdating)
        menu(item, states).onToggleWatchlist?()
        XCTAssertFalse(menu(item, states).inWatchlist)

        server.answer(.applied)
        try await waitUntil("the first answer") { !menu(item, states).isUpdating }
        menu(item, states).onToggleWatchlist?()
        try await waitUntil("the second write") { server.isAsked }
        server.answer(.applied)
        try await waitUntil("the second answer") { !menu(item, states).isUpdating }
        XCTAssertTrue(menu(item, states).isFavorite)
        XCTAssertTrue(menu(item, states).inWatchlist)
    }

    /// A list as a page hosts it: its cards come and go, as when the open
    /// iPhone Duo's search changes its layout, and the page stays.
    private struct Page: View {
        let titles: Titles
        let slot: Slot
        let states: MediaCardStates

        var body: some View {
            Group {
                if slot.showsCards {
                    ForEach(titles.items) { CatalogGridCard(item: $0, widthOverride: 110, onItemTap: { _ in }, states: states) }
                } else {
                    Color.clear
                }
            }
            .updatesMediaCardStates(states, for: titles.items)
            .onChange(of: titles.items, initial: true) { _, items in titles.updatedFor = items }
        }
    }

    func testAChangeLastsUntilTheListBringsAnotherState() async throws {
        let server = Server(), states = MediaCardStates(writes: server.writes)
        let item = Self.title(1), other = Self.title(2), newer = Self.title(1, state: #""played":false,"watched_count":1"#)
        let titles = Titles([item, other]), slot = Slot()
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = UIHostingController(rootView: Page(titles: titles, slot: slot, states: states)
            .environment(AppRouter()).environmentObject(OverlayPrefsStore()))
        window.isHidden = false
        defer { window.isHidden = true }

        func isWatched() -> Bool { menu(item, states).isWatched }
        func show(_ items: [BrowseItem]) async throws {
            titles.items = items
            try await waitUntil("the page to take the list", timeout: .seconds(20)) {
                window.layoutIfNeeded()
                return titles.updatedFor == items
            }
        }
        func markWatched() async throws {
            menu(item, states).onToggleWatched?()
            try await waitUntil("the write") { server.isAsked }
            server.answer(.applied)
            try await waitUntil("the answer") { !menu(item, states).isUpdating }
            XCTAssertTrue(isWatched())
        }

        try await show([item, other])
        try await markWatched()
        try await show([item, other, Self.title(3)])
        XCTAssertTrue(isWatched(), "the list still has the state from before the change")

        // The server's newer state counts, also while no card is there to see it.
        slot.showsCards = false
        try await show([newer, other])
        XCTAssertFalse(isWatched())
        try await show([item, other])
        XCTAssertFalse(isWatched(), "the old state coming back doesn't bring the change back")

        try await markWatched()
        try await show([other])
        XCTAssertFalse(isWatched(), "a title that left the list is forgotten")

        // A change being saved outlasts a list without its title.
        try await show([item, other])
        menu(item, states).onToggleWatched?()
        try await waitUntil("the write") { server.isAsked }
        try await show([other])
        XCTAssertTrue(menu(item, states).isUpdating)
        server.answer(.applied)
        try await waitUntil("the answer") { !menu(item, states).isUpdating }
    }

    func testATitleListedTwiceDoesNotHideOneThatLeft() async throws {
        let server = Server(), states = MediaCardStates(writes: server.writes), item = Self.title(1), other = Self.title(2)
        _ = states.state(for: other)
        menu(item, states).onToggleWatched?()
        try await waitUntil("the write") { server.isAsked }
        server.answer(.applied)
        try await waitUntil("the answer") { !menu(item, states).isUpdating }

        states.update(for: [other, other])
        XCTAssertFalse(menu(item, states).isWatched)
    }
}
#endif
