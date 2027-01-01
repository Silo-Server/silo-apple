#if os(tvOS)
import SwiftUI
import UIKit
import XCTest
@testable import Silo

/// A request page's title is always text, so a long one used to push the
/// Request button past the bottom of the hero, which clips it.
@MainActor
final class TVDetailHeroHeightTests: XCTestCase {
    private static let synopsis = String(repeating: "A long description that fills every line it is given. ", count: 12)
    private static let twoLineTitle = "Harry Potter and the Philosopher's Stone"
    private static let fourLineTitle = "The Extraordinarily Long and Winding Adventure of Everyone: "
        + "How the Whole Village Came Together One Winter to Build a Bridge Across the Widest River Anyone Had Ever Seen"

    func testShortTextKeepsTheMinimumHeight() {
        let hero = HostedHero(title: "Heat", overview: "A short line.")
        XCTAssertEqual(hero.height, TVDetailLayout.heroHeight, accuracy: 0.5)
        hero.assertButtonFits()
    }

    func testTallTextGrowsTheHeroAroundTheButton() {
        for title in [Self.twoLineTitle, Self.fourLineTitle] {
            for status in [false, true] {
                let hero = HostedHero(title: title, overview: Self.synopsis, showsStatus: status)
                hero.assertButtonFits("\(title), status: \(status)")
                // Line limits stop the growth while the button is on screen.
                XCTAssertLessThanOrEqual(hero.height, 1_000, "\(title), status: \(status)")
            }
        }
    }

    func testHeightFollowsTheContentBackDown() {
        let hero = HostedHero(title: Self.fourLineTitle, overview: Self.synopsis)
        let tall = hero.height
        XCTAssertGreaterThan(tall, TVDetailLayout.heroHeight)
        hero.model.title = "Heat"
        hero.settle()
        XCTAssertEqual(hero.height, TVDetailLayout.heroHeight, accuracy: 0.5)
        hero.model.title = Self.fourLineTitle
        hero.settle()
        XCTAssertEqual(hero.height, tall, accuracy: 0.5)
        hero.assertButtonFits()
    }

    func testARequestLandingKeepsTheButtonInView() {
        let hero = HostedHero(title: Self.fourLineTitle, overview: Self.synopsis)
        let before = hero.height
        for showsStatus in [true, false] {
            withAnimation(.smooth(duration: 0.3)) { hero.model.showsStatus = showsStatus }
            hero.settle()
            hero.assertButtonFits("status: \(showsStatus)")
        }
        XCTAssertEqual(hero.height, before, accuracy: 0.5)
    }

    /// Measuring on each focus move stalled older Apple TVs.
    func testAButtonChangingWidthNeverResizesTheHero() {
        let hero = HostedHero(title: Self.fourLineTitle, overview: Self.synopsis)
        let resizes = hero.model.heights.count
        for width: CGFloat in [420, 300, 420] {
            withAnimation(.easeOut(duration: 0.1)) { hero.model.buttonWidth = width }
            hero.settle { abs(hero.model.button.width - width) < 0.5 }
        }
        XCTAssertEqual(hero.model.heights.count, resizes)
    }
}

@MainActor
private final class HostedHero {
    let model = HeroModel()
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080))

    var height: CGFloat { model.heights.last ?? 0 }

    init(title: String, overview: String, showsStatus: Bool = false) {
        model.title = title
        model.overview = overview
        model.showsStatus = showsStatus
        window.rootViewController = UIHostingController(rootView: HeroPage(model: model).environment(\.locale, Locale(identifier: "en_US")))
        window.makeKeyAndVisible()
        settle()
    }

    deinit { MainActor.assumeIsolated { window.isHidden = true } }

    /// Runs until `ready` and the geometry has stopped changing.
    func settle(until ready: () -> Bool = { true }) {
        var last = (CGRect.null, -1)
        var quiet = 0
        for _ in 0..<200 where quiet < 10 {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            let now = (model.button, model.heights.count)
            quiet = now == last && !model.heights.isEmpty && ready() ? quiet + 1 : 0
            last = now
        }
        XCTAssertEqual(quiet, 10, "layout never settled")
    }

    func assertButtonFits(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(model.button.height, 76, accuracy: 0.5, message, file: file, line: line)
        // Room for the focused button's scale and shadow.
        XCTAssertLessThanOrEqual(model.button.maxY + 19.5, height, message, file: file, line: line)
    }
}

@MainActor
@Observable
private final class HeroModel {
    var title = ""
    var overview = ""
    var showsStatus = false
    var buttonWidth: CGFloat = 300
    @ObservationIgnored var heights: [CGFloat] = []
    @ObservationIgnored var button = CGRect.null
}

private struct HeroPage: View {
    let model: HeroModel

    var body: some View {
        ScrollView {
            TVDetailHero(
                title: model.title, logoUrl: nil, backdropUrl: nil, backdropThumbhash: nil,
                eyebrow: "Not in your library", sourceTokens: ["Adventure", "Fantasy"], ratingChip: "PG",
                overview: model.overview, factsLine: ["2001", "2h 32m"], starringText: "Directed by Chris Columbus",
                playbackSummary: TVPlaybackSelectionSummary(version: nil, audio: nil, subtitles: nil),
                showsPlaybackSummary: false, reservesPlaybackSummary: false,
                heroHeight: TVDetailLayout.heroHeight + (model.showsStatus ? 120 : 0),
                growsToFitText: true,
                actions: {
                    Color.white.frame(width: model.buttonWidth, height: 76)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("hero")) } action: { model.button = $0 }
                },
                // About as tall as the request page's status strip.
                belowSynopsis: { if model.showsStatus { Color.clear.frame(height: 118) } }
            )
            .coordinateSpace(.named("hero"))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.heights.append($0) }
        }
        .ignoresSafeArea()
    }
}
#endif
