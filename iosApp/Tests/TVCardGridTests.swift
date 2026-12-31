#if os(tvOS)
import SwiftUI
import XCTest
@testable import Silo

@MainActor
final class TVCardGridTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws { window?.isHidden = true }

    // MARK: Where cards stand

    func testARowIsAsTallAsItsTallestCard() {
        let poster = CGSize(width: 200, height: 300), cover = CGSize(width: 200, height: 200)
        let metrics = TVCardGridMetrics(
            columnCount: 2, columnSpacing: 40, rowSpacing: 60,
            artwork: [cover, cover, cover, poster, poster], captions: [30, 60, 60, 30, 30]
        )
        XCTAssertEqual(metrics.rows, [0, 320, 710, 1100])
        XCTAssertEqual(metrics.height, 1040, "nothing below the last row")
        XCTAssertEqual(metrics.minimumWidth, 440)
        // Columns share the width, and a card stands in the middle of its own.
        XCTAssertEqual(metrics.frame(at: 3, width: 640), CGRect(x: 390, y: 320, width: 200, height: 300))
    }

    func testRowsOnScreen() {
        let card = CGSize(width: 100, height: 90)
        let metrics = TVCardGridMetrics(
            columnCount: 3, columnSpacing: 0, rowSpacing: 10,
            artwork: Array(repeating: card, count: 10), captions: Array(repeating: 0, count: 10)
        )
        XCTAssertEqual(metrics.rowCount, 4)
        XCTAssertEqual(metrics.rows(from: -50, to: 20), 0..<1)
        XCTAssertEqual(metrics.rows(from: 150, to: 250), 1..<3)
        XCTAssertEqual(metrics.items(in: 2..<4), 6..<10, "the last row is short")
        XCTAssertTrue(metrics.rows(from: 400, to: 900).isEmpty)
        XCTAssertTrue(metrics.rows(from: -900, to: 0).isEmpty)
    }

    func testPositionedGridFindsTheLastPartialRowWithoutLoadingEarlierCards() {
        let grid = TVCardGridMetrics(
            positions: 60_002, columnCount: 6, columnSpacing: 40, rowSpacing: 60,
            size: CGSize(width: 260, height: 390), caption: 70
        )
        let last = grid.frame(at: 60_001, width: 1760)
        XCTAssertEqual(last, CGRect(x: 300, y: 5_200_000, width: 260, height: 390))
        XCTAssertEqual(grid.height, last.maxY + 70)
        XCTAssertEqual(grid.items(in: grid.rows(from: last.minY, to: grid.height + 100)), 60_000..<60_002)
        XCTAssertTrue(grid.rows(from: grid.height, to: grid.height + 100).isEmpty)
    }

    func testHoldingSpeedsUpOnlyUntilTheFirstSlowerStepInEitherDirection() {
        let page = UIScrollView(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        page.contentSize = CGSize(width: 1920, height: 50_000)
        let scroll = TVLibraryScroll()
        for direction: CGFloat in [-1, 1] {
            page.contentOffset.y = 10_000
            scroll.leftGrid(at: page.contentOffset.y, time: 0)
            func step(_ points: CGFloat, time: Double) -> CGFloat {
                let initial = page.contentOffset.y
                page.contentOffset.y += direction * points
                scroll.advance(page, time: time)
                return direction * (page.contentOffset.y - initial)
            }
            for i in 1...12 { XCTAssertEqual(step(100, time: Double(i) / 60), 100) }
            XCTAssertEqual(step(100, time: 1.9), 100)
            XCTAssertEqual(step(100, time: 2), 150)
            XCTAssertEqual(step(85, time: 2.02), 85)
            // An animation can deliver a larger delta after a dropped frame.
            XCTAssertEqual(step(250, time: 2.07), 250)
        }
    }

    func testOnlyTheSmallCorrectionOnReturnFromFastScrollingIsSuppressed() {
        let scroll = TVLibraryScroll()
        for delta: CGFloat in [-66, 70] {
            scroll.leftGrid(at: 500, time: 1)
            scroll.landed(at: 3500, visible: true, time: 3)
            XCTAssertEqual(scroll.target(for: 3500 + delta), 3500)
            XCTAssertEqual(scroll.target(for: 3500 + delta), 3500 + delta)
        }
        scroll.leftGrid(at: 500, time: 1)
        scroll.landed(at: 3500, visible: false, time: 3)
        XCTAssertEqual(scroll.target(for: 3440), 3440)
        scroll.leftGrid(at: 500, time: 1)
        scroll.landed(at: 3500, visible: true, time: 3)
        XCTAssertEqual(scroll.target(for: 4020), 4020)
    }

    func testAnEpisodeCodeIsEnoughForASecondLine() throws {
        let decoder = HTTPClient.makeJSONDecoder()
        func height(season: Int? = nil, episode: Int? = nil, type: String = "episode", series: String = "Series") throws -> CGFloat {
            // The first row is SwiftUI. The grid measures the row below it.
            var items = try (0..<7).map {
                let kind = $0 == 6 ? type : "episode"
                let json = #"{"content_id":"\#($0)","type":"\#(kind)","title":"Series","series_title":"Series"}"#
                return try decoder.decode(BrowseItem.self, from: Data(json.utf8))
            }
            items[6].seasonNumber = season
            items[6].episodeNumber = episode
            items[6].seriesTitle = series
            let grid = TVCatalogGrid(items: items, isLoading: false, hasMore: false, onItemTap: { _ in }, onNearEnd: { _ in })
            let host = UIHostingController(rootView: grid.environment(AppRouter()).environmentObject(OverlayPrefsStore.shared))
            return host.sizeThatFits(in: CGSize(width: 1760, height: 2000)).height
        }

        let oneLine = try height()
        XCTAssertEqual(try height(season: 0), oneLine)
        XCTAssertEqual(try height(episode: 1), oneLine)
        XCTAssertEqual(try height(season: 0, episode: 1, type: "movie"), oneLine)

        let twoLines = try height(season: 0, episode: 1)
        XCTAssertGreaterThan(twoLines, oneLine)
        XCTAssertEqual(try height(series: "Another series"), twoLines)
    }

    // MARK: Focus

    @Observable final class Page {
        var items: [BrowseItem] = []
        var focusRequest = 0
    }

    private struct Library: View {
        let page: Page
        var body: some View {
            ScrollView {
                VStack {
                    Button("Sort") {}
                    TVCatalogGrid(
                        items: page.items, isLoading: false, hasMore: false,
                        onItemTap: { _ in }, onNearEnd: { _ in }, focusRequest: page.focusRequest
                    )
                    .padding(.horizontal, 80)
                }
            }
        }
    }

    func testAClaimEntersAtTheFirstCardAndFocusStaysAsTitlesArrive() async throws {
        let page = Page()
        page.items = try titles(0..<100)
        try show(Library(page: page))
        try await wait("the page takes focus") { self.focusedItem != nil }

        page.focusRequest = 1
        try await wait("focus enters the grid") { self.focusedCard?.minX == 80 }

        page.items = try titles(0..<200)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(focusedCard?.minX, 80)
        XCTAssertLessThan(cells.count, 40, "only the rows near the screen are built")
    }

    func testAClaimWaitsForTheFirstTitle() async throws {
        let page = Page()
        page.focusRequest = 1
        try show(Library(page: page))
        try await wait("the page takes focus") { self.focusedItem != nil }
        page.items = try titles(0..<10)
        try await wait("focus enters the grid") { self.focusedCard?.minX == 80 }
    }

    /// It went to the first thing on the page.
    func testFocusStaysInTheFirstRowWhenItsTitleGoes() async throws {
        let page = Page()
        page.items = try titles(0..<20)
        try show(Library(page: page))
        try await wait("the page takes focus") { self.focusedItem != nil }
        page.focusRequest = 1
        try await wait("focus enters the grid") { self.focusedCard?.minX == 80 }
        let third = try XCTUnwrap(focusItems.first { $0.frame.minX > 500 && $0.frame.height > 200 }).item
        try moveFocus(to: third)
        try await wait("focus is on the third title") { (self.focusedCard?.minX ?? 0) > 500 }
        try await Task.sleep(for: .milliseconds(500))
        let place = try XCTUnwrap(focusedCard)

        for _ in 0..<2 {
            withAnimation { _ = page.items.remove(at: 2) }
            try await Task.sleep(for: .milliseconds(900))
            XCTAssertEqual(try XCTUnwrap(focusedCard).minX, place.minX, accuracy: 2)
        }
    }

    func testFocusGoesToTheFirstRowWhenTheOnlyTitleBelowItGoes() async throws {
        let page = Page()
        page.items = try titles(0..<7)
        try show(Library(page: page))
        try await wait("the page takes focus") { self.focusedItem != nil }
        // The page takes focus to its first card as it opens.
        try await wait("the title below is there") { self.cell("6") != nil }
        try await Task.sleep(for: .milliseconds(500))
        try moveFocus(to: XCTUnwrap(cell("6")))
        try await wait("focus is on the title below") { self.focusedTitle == "card.6" }
        try await Task.sleep(for: .milliseconds(500))
        withAnimation { _ = page.items.removeLast() }
        try await wait("the last title of the first row has focus") { (self.focusedCard?.minX ?? 0) > 1400 }
    }

    /// The grid in a page of its own, without SwiftUI's focus around it.
    private final class Host: UIViewController {
        let grid = TVCardGridView()
        var target: UIFocusEnvironment?
        private var revision = 0
        override var preferredFocusEnvironments: [UIFocusEnvironment] { [target ?? grid] }

        override func viewDidLoad() {
            let page = UIScrollView(frame: view.bounds)
            view.addSubview(page)
            page.addSubview(grid)
        }

        func show(
            _ ids: [String], columns: Int = 5, direction: LayoutDirection = .leftToRight,
            locale: Locale = .current, card: @escaping (String) -> any View & Equatable = { _ in Color.red }
        ) {
            revision += 1
            var environment = EnvironmentValues()
            environment.layoutDirection = direction
            environment.locale = locale
            let metrics = TVCardGridMetrics(
                columnCount: columns, columnSpacing: 40, rowSpacing: 60,
                artwork: ids.map { _ in CGSize(width: 200, height: 300) }, captions: ids.map { _ in 57 }
            )
            grid.frame = CGRect(x: 80, y: 100, width: 1760, height: metrics.height)
            grid.update(
                to: .init(ids: ids, metrics: metrics, revision: revision), environment: environment,
                card: { index, _ in card(ids[index]) },
                actions: { TVCardActions(select: {}, accessibilityLabel: { "" }, accessibilityIdentifier: "card.\(ids[$0])") },
                onShow: { _ in }, onRowVisibilityChange: nil
            )
            grid.layoutIfNeeded()
        }

        func focus(_ cell: UICollectionViewCell?) {
            target = cell
            setNeedsFocusUpdate()
            updateFocusIfNeeded()
            target = nil
        }
    }

    func testPositionBecomesActionableInPlaceAndCanReturnToCursorPaging() async throws {
        let host = Host()
        try show(host)
        host.show((0..<100).map(String.init))
        var selected: Int?
        let metrics = TVCardGridMetrics(
            positions: 10_000, columnCount: 5, columnSpacing: 40, rowSpacing: 60,
            size: CGSize(width: 200, height: 300), caption: 57
        )
        func update(loaded: Bool) {
            host.grid.frame.size.height = metrics.height
            host.grid.update(
                to: .init(metrics: metrics, revision: loaded ? 3 : 2), environment: EnvironmentValues(),
                card: { _, _ in loaded ? Color.red : Color.gray },
                actions: { index in
                    TVCardActions(select: { if loaded { selected = index } }, accessibilityLabel: { "" },
                                  accessibilityIdentifier: loaded ? "card.\(index)" : "loading.\(index)")
                },
                onShow: { _ in }, onRowVisibilityChange: nil
            )
            host.grid.layoutIfNeeded()
        }
        update(loaded: false)
        let slot = try XCTUnwrap(cells.first { $0.accessibilityIdentifier == "loading.7" })
        host.focus(slot)
        try await wait("focus is on the loading position") { self.focusedTitle == "loading.7" }
        _ = slot.accessibilityActivate()
        XCTAssertNil(selected)
        update(loaded: true)
        XCTAssertTrue(slot === cell("7"))
        XCTAssertEqual(focusedTitle, "card.7")
        _ = slot.accessibilityActivate()
        XCTAssertEqual(selected, 7)
        host.show((0..<200).map(String.init))
        XCTAssertNotNil(cell("7"))
    }

    func testFocusStaysOnItsTitleAndMovesToTheNextWhenThatGoes() async throws {
        let host = Host()
        try show(host)
        host.show((0..<40).map(String.init))
        host.focus(cell("7"))
        try await wait("focus is on the title") { self.focusedTitle == "card.7" }

        host.show((0..<40).filter { $0 != 6 }.map(String.init))
        try await wait("the title moved to the left") { self.cell("7").map { self.frame($0).minX } == self.cell("1").map { self.frame($0).minX } }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(focusedTitle, "card.7")

        host.show((0..<40).filter { $0 != 6 && $0 != 7 }.map(String.init))
        try await wait("the next title has its place") { self.focusedTitle == "card.8" }

        // The last title goes, and then most of the list.
        host.show((0..<9).map(String.init))
        try await wait("focus stays on it") { self.focusedTitle == "card.8" }
        host.show((0..<8).map(String.init))
        try await wait("the last title is the nearest") { self.focusedTitle == "card.7" }
        host.show(["0", "1", "2"])
        try await wait("focus is still in the grid") { self.focusedTitle == "card.2" }
    }

    func testFocusStaysInTheGridWhenMostOfItGoes() async throws {
        let host = Host()
        try show(host)
        for focused in ["6", "12", "17"] {
            host.show((0..<40).map(String.init))
            host.focus(cell(focused))
            try await wait("focus is on the title") { self.focusedTitle == "card.\(focused)" }
            host.show(["0", "1", "2"])
            try await wait("focus is on one of the rest") { self.focusedTitle.map(["card.0", "card.1", "card.2"].contains) == true }
        }
    }

    /// Every row passed on the way up used to stay, with its artwork.
    func testRowsLeftBehindAreUsedAgain() async throws {
        let host = Host()
        try show(host)
        host.show((0..<150).map(String.init))
        let page = try XCTUnwrap(host.grid.superview as? UIScrollView)
        page.contentSize = CGSize(width: 1920, height: host.grid.frame.maxY)
        func go(to row: Int) async throws {
            host.focus(cell(String(row * 5)))
            // As focus scrolls a page.
            page.setContentOffset(CGPoint(x: 0, y: max(0, CGFloat(row) * 417 - 200)), animated: true)
            try await Task.sleep(for: .milliseconds(450))
            XCTAssertEqual(focusedTitle, "card.\(row * 5)")
        }
        for row in 1...12 { try await go(to: row) }
        for row in (2...11).reversed() { try await go(to: row) }
        XCTAssertLessThanOrEqual(cells.count, 35, "seven rows: the ones on screen, one on each side and spares")
    }

    func testAnExistingTitleCanChangeAsTheNextPageArrives() async throws {
        struct Title: UIViewRepresentable, Equatable {
            static let tag = 1
            let text: String
            func makeUIView(context: Context) -> UILabel { UILabel() }
            func updateUIView(_ label: UILabel, context: Context) {
                label.tag = Self.tag
                label.text = text
                label.accessibilityLanguage = context.environment.locale.identifier
            }
        }

        let host = Host()
        try show(host)
        func label() -> UILabel? { cell("a")?.viewWithTag(Title.tag) as? UILabel }
        let english = Locale(identifier: "en"), french = Locale(identifier: "fr")

        host.show(["a"], locale: english) { _ in Title(text: "First") }
        try await wait("the first title is on screen") { label()?.text == "First" }
        let original = try XCTUnwrap(cell("a"))

        func page(_ id: String) -> Title { Title(text: id == "a" ? "Changed" : "Second") }
        host.show(["a", "b"], locale: english, card: page)
        try await wait("the same card shows its new title") { label()?.text == "Changed" }
        XCTAssertTrue(cell("a") === original)
        XCTAssertEqual(label()?.accessibilityLanguage, "en")

        host.show(["a", "b"], locale: french, card: page)
        try await wait("the unchanged title follows the language of the page") { label()?.accessibilityLanguage == "fr" }
        XCTAssertTrue(cell("a") === original)
    }

    func testATitleCanBeListedTwice() throws {
        let host = Host()
        try show(host)
        host.show(["a", "b", "a"])
        XCTAssertEqual(cells.filter { $0.accessibilityIdentifier == "card.a" }.count, 2)
    }

    func testMirroredInRightToLeft() throws {
        let host = Host()
        try show(host)
        host.show(["a", "b"], columns: 2)
        XCTAssertLessThan(frame(try XCTUnwrap(cell("a"))).minX, frame(try XCTUnwrap(cell("b"))).minX)
        host.show(["a", "b"], columns: 2, direction: .rightToLeft)
        XCTAssertGreaterThan(frame(try XCTUnwrap(cell("a"))).minX, frame(try XCTUnwrap(cell("b"))).minX)
    }

    // MARK: Support

    private var focusedItem: UIFocusItem? { window.flatMap { UIFocusSystem.focusSystem(for: $0)?.focusedItem } }
    private var focusedCard: CGRect? {
        guard let window, let item = focusedItem, item.frame.height > 200,
              let container = item.parentFocusEnvironment?.focusItemContainer else { return nil }
        return container.coordinateSpace.convert(item.frame, to: window)
    }
    /// Everything on screen that can take focus, from left to right.
    private var focusItems: [(item: UIFocusItem, frame: CGRect)] {
        guard let window else { return [] }
        var seen = Set<ObjectIdentifier>(), found: [(item: UIFocusItem, frame: CGRect)] = []
        func visit(_ place: UIFocusEnvironment) {
            guard seen.insert(ObjectIdentifier(place)).inserted, let container = place.focusItemContainer else { return }
            let space = container.coordinateSpace
            for item in container.focusItems(in: space.convert(window.bounds, from: window)) {
                if item.canBecomeFocused { found.append((item, space.convert(item.frame, to: window))) }
                visit(item)
            }
        }
        func visitViews(_ view: UIView) { visit(view); view.subviews.forEach(visitViews) }
        visitViews(window)
        return found.sorted { $0.frame.minX < $1.frame.minX }
    }
    private var cells: [UICollectionViewCell] {
        func all(_ view: UIView) -> [UICollectionViewCell] { ((view as? UICollectionViewCell).map { [$0] } ?? []) + view.subviews.flatMap(all) }
        return window.map(all) ?? []
    }

    private var focusedTitle: String? { (focusedItem as? UICollectionViewCell)?.accessibilityIdentifier }
    private func cell(_ title: String) -> UICollectionViewCell? { cells.first { $0.accessibilityIdentifier == "card.\(title)" } }
    private func frame(_ cell: UICollectionViewCell) -> CGRect { cell.convert(cell.bounds, to: nil) }
    private func titles(_ range: Range<Int>) throws -> [BrowseItem] {
        let decoder = HTTPClient.makeJSONDecoder()
        return try range.map {
            try decoder.decode(BrowseItem.self, from: Data(#"{"content_id":"\#($0)","type":"movie","title":"Title \#($0)","year":2024}"#.utf8))
        }
    }

    /// Hands focus to `target`, as a press of the remote would.
    private final class PageHost: UIHostingController<AnyView> {
        var target: UIFocusEnvironment?
        override var preferredFocusEnvironments: [UIFocusEnvironment] { target.map { [$0] } ?? super.preferredFocusEnvironments }
    }

    private func moveFocus(to item: UIFocusEnvironment) throws {
        let host = try XCTUnwrap(window?.rootViewController as? PageHost)
        let system = try XCTUnwrap(UIFocusSystem.focusSystem(for: host))
        host.target = item
        system.requestFocusUpdate(to: host)
        system.updateFocusIfNeeded()
        host.target = nil
    }

    private func show(_ view: some View) throws {
        try show(PageHost(rootView: AnyView(view.environment(AppRouter()).environmentObject(OverlayPrefsStore.shared))))
    }

    private func show(_ controller: UIViewController) throws {
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.windowLevel = .alert + 1
        window.makeKeyAndVisible()
        self.window = window
    }

    private func wait(_ what: String, line: UInt = #line, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(ready(), what, line: line)
    }
}
#endif
