#if os(tvOS)
import SwiftUI
import XCTest
@testable import Silo

/// The native rows and list of the Apple TV player.
@MainActor
final class TVPlayerCollectionTests: XCTestCase {
    private var window: UIWindow?
    private let format = LiveTVFormat(zone: .gmt, locale: Locale(identifier: "en_US"))
    private let now = Date(timeIntervalSinceReferenceDate: 0)

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    private func item(_ id: Int, row: Bool = false, favorite: Bool = false) -> TVPlayerItem {
        var channel = LiveTVChannel(id: "\(id)", name: "Channel \(id)")
        channel.favorite = favorite
        let face = TVPlayerChannelFace(item: LiveTVOnNowItem(channel: channel), now: now, format: format)
        return TVPlayerItem(id: "\(id)", content: row ? .channelRow(face) : .channelCard(face))
    }

    private func model(
        _ items: [TVPlayerItem], start: String? = nil, place: TVPlayerCollectionPlace, isList: Bool = false,
        onVisible: ((String, Bool) -> Void)? = nil
    ) -> TVPlayerCollection {
        TVPlayerCollection(
            shape: isList ? .column(rowHeight: 114) : .row(card: TVPlayerChannelCardCell.size), items: items, start: start,
            place: place, onFocus: { _ in }, onSelect: { _ in }, onVisible: onVisible
        )
    }

    private func show(_ model: TVPlayerCollection, direction: LayoutDirection = .leftToRight) throws -> (TVPlayerCollectionView, UICollectionView) {
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        let view = TVPlayerCollectionView(model)
        view.frame = CGRect(x: 0, y: 0, width: 1920, height: 600)
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(view)
        window.isHidden = false
        self.window = window
        view.update(model, locale: format.locale, direction: direction, isEnabled: true)
        view.layoutIfNeeded()
        return (view, try XCTUnwrap(view.subviews.compactMap { $0 as? UICollectionView }.first))
    }

    private func canFocus(_ index: Int, _ view: TVPlayerCollectionView, _ list: UICollectionView) -> Bool {
        view.collectionView(list, canFocusItemAt: IndexPath(item: index, section: 0))
    }

    func testARowIsEnteredAtTheCardItWasLeftFrom() throws {
        let place = TVPlayerCollectionPlace()
        let (view, list) = try show(model((0..<20).map { item($0) }, start: "9", place: place))
        XCTAssertNotNil(list.cellForItem(at: IndexPath(item: 9, section: 0)), "It opens on the channel playing")
        XCTAssertTrue(canFocus(9, view, list))
        XCTAssertFalse(canFocus(8, view, list), "There is one way in")
        place.item = "11"
        XCTAssertTrue(canFocus(11, view, list))
        XCTAssertFalse(canFocus(9, view, list))
    }

    func testTheCardAfterARemovedOneTakesItsPlace() throws {
        let place = TVPlayerCollectionPlace()
        place.item = "2"
        let (view, _) = try show(model([1, 2, 3].map { item($0) }, place: place))
        view.update(model([1, 3].map { item($0) }, place: place), locale: format.locale, direction: .leftToRight, isEnabled: true)
        XCTAssertEqual(place.item, "3")
        view.update(model([item(1)], place: place), locale: format.locale, direction: .leftToRight, isEnabled: true)
        XCTAssertEqual(place.item, "1", "The last one has none after it")
    }

    func testRowsThatComeInAboveLeaveTheListWhereItIs() throws {
        let place = TVPlayerCollectionPlace()
        let (view, list) = try show(model((40..<80).map { item($0, row: true) }, start: "60", place: place, isList: true))
        let cell = try XCTUnwrap(list.cellForItem(at: IndexPath(item: 20, section: 0)))
        let before = cell.convert(cell.bounds, to: view).minY
        view.update(
            model((0..<80).map { item($0, row: true) }, start: "60", place: place, isList: true), locale: format.locale,
            direction: .leftToRight, isEnabled: true
        )
        view.layoutIfNeeded()
        let after = try XCTUnwrap(list.cellForItem(at: IndexPath(item: 60, section: 0)))
        XCTAssertEqual(after.convert(after.bounds, to: view).minY, before, accuracy: 1)
    }

    /// Nothing else takes focus from outside, so the way in must be on screen.
    func testAListLeftFarDownShowsItsWayInAgain() throws {
        let place = TVPlayerCollectionPlace()
        let items = (0..<200).map { item($0, row: true) }
        let (view, list) = try show(model(items, start: "3", place: place, isList: true))
        place.item = "150"
        list.scrollToItem(at: IndexPath(item: 150, section: 0), at: .centeredVertically, animated: false)
        view.update(model(items, start: "3", place: place, isList: true), locale: format.locale, direction: .leftToRight, isEnabled: true)
        view.layoutIfNeeded()
        XCTAssertNotNil(list.cellForItem(at: IndexPath(item: 150, section: 0)), "It stays where the viewer was")

        // "All Channels" was picked again in the side menu.
        place.item = nil
        view.update(model(items, start: "3", place: place, isList: true), locale: format.locale, direction: .leftToRight, isEnabled: true)
        view.layoutIfNeeded()
        XCTAssertNotNil(list.cellForItem(at: IndexPath(item: 3, section: 0)))
        XCTAssertTrue(canFocus(3, view, list))
    }

    func testARowReadAgainAroundAnotherChannelShowsIt() throws {
        let place = TVPlayerCollectionPlace()
        let (view, list) = try show(model((0..<21).map { item($0) }, start: "10", place: place))
        place.item = "20"
        view.update(model((0..<21).map { item($0) }, start: "20", place: place), locale: format.locale, direction: .leftToRight, isEnabled: true)
        view.layoutIfNeeded()
        view.update(model((20..<60).map { item($0) }, start: "20", place: place), locale: format.locale, direction: .leftToRight, isEnabled: true)
        view.layoutIfNeeded()
        XCTAssertNotNil(list.cellForItem(at: IndexPath(item: 0, section: 0)))
    }

    func testAnUnplayableChannelAndALaterProgramSaySo() throws {
        var channel = LiveTVChannel(id: "1", name: "Harbor")
        channel.unplayable = "source_down"
        let face = TVPlayerChannelFace(item: LiveTVOnNowItem(channel: channel), now: now, format: format)
        let (_, list) = try show(model(
            [TVPlayerItem(id: "1", content: .channelRow(face))], place: TVPlayerCollectionPlace(), isList: true
        ))
        let cell = try XCTUnwrap(list.cellForItem(at: IndexPath(item: 0, section: 0)))
        let text = AppLanguage.string(.tvLiveUnplayable, locale: format.locale)
        XCTAssertTrue(cell.accessibilityLabel?.contains(text) == true)
    }

    func testAChangedChannelKeepsItsCell() throws {
        let place = TVPlayerCollectionPlace()
        let (view, list) = try show(model([1, 2].map { item($0, row: true) }, place: place, isList: true))
        let cell = try XCTUnwrap(list.cellForItem(at: IndexPath(item: 1, section: 0)))
        view.update(
            model([item(1, row: true), item(2, row: true, favorite: true)], place: place, isList: true),
            locale: format.locale, direction: .leftToRight, isEnabled: true
        )
        view.layoutIfNeeded()
        XCTAssertIdentical(list.cellForItem(at: IndexPath(item: 1, section: 0)), cell, "Or it would lose focus")
    }

    func testARowReadsFromTheRightInArabic() throws {
        let place = TVPlayerCollectionPlace()
        let (view, list) = try show(model((0..<20).map { item($0) }, place: place), direction: .rightToLeft)
        let first = try XCTUnwrap(list.cellForItem(at: IndexPath(item: 0, section: 0)))
        XCTAssertEqual(first.convert(first.bounds, to: view).maxX, 1920 - TVPlayerMetrics.margin, accuracy: 1)
    }

    func testVoiceOverHearsTheWholeCard() throws {
        let (_, list) = try show(model([item(7)], place: TVPlayerCollectionPlace()))
        let cell = try XCTUnwrap(list.cellForItem(at: IndexPath(item: 0, section: 0)))
        XCTAssertTrue(cell.isAccessibilityElement)
        XCTAssertTrue(cell.accessibilityLabel?.hasPrefix("Channel 7") == true)
        XCTAssertTrue(cell.accessibilityTraits.contains(.button))
    }

    func testOnlyACardWithAPanelOffersMore() throws {
        var row = model(
            [item(1), TVPlayerItem(id: "all", content: .allChannels(scope: "News"))], place: TVPlayerCollectionPlace()
        )
        row.onHold = { _, _ in true }
        let (_, list) = try show(row)
        XCTAssertEqual(try XCTUnwrap(list.cellForItem(at: IndexPath(item: 0, section: 0))).accessibilityCustomActions?.count, 1)
        XCTAssertNil(try XCTUnwrap(list.cellForItem(at: IndexPath(item: 1, section: 0))).accessibilityCustomActions)
    }

    func testEachRowOnScreenIsCountedOnce() throws {
        var shown: [String] = []
        _ = try show(model((0..<40).map { item($0, row: true) }, place: TVPlayerCollectionPlace(), isList: true) { id, isVisible in
            if isVisible { shown.append(id) }
        })
        XCTAssertFalse(shown.isEmpty)
        XCTAssertLessThan(shown.count, 12)
        XCTAssertEqual(Set(shown).count, shown.count)
    }
}
#endif
