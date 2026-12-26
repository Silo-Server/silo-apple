#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

/// Portrait detail pages on iPhone Duo and iPad.
@MainActor
final class PhoneDetailCenteredColumnTests: XCTestCase {
    func testPadVideoCentresOnlyInRegularWindows() {
        XCTAssertTrue(PhoneDetailHeroLayout.usesCenteredColumn(
            isPhoneIdiom: false, isPadVideo: true, horizontalSizeClass: .regular, verticalSizeClass: .regular
        ))
        XCTAssertFalse(PhoneDetailHeroLayout.usesCenteredColumn(
            isPhoneIdiom: false, isPadVideo: true, horizontalSizeClass: .compact, verticalSizeClass: .regular
        ))
    }

    func testPhoneCentresOnlyInRegularWindows() {
        // Open iPhone Duo, portrait (669 x 951pt).
        XCTAssertTrue(PhoneDetailHeroLayout.usesCenteredColumn(
            isPhoneIdiom: true, horizontalSizeClass: .regular, verticalSizeClass: .regular
        ))
        // Folded iPhone Duo and every iPhone in portrait.
        XCTAssertFalse(PhoneDetailHeroLayout.usesCenteredColumn(
            isPhoneIdiom: true, horizontalSizeClass: .compact, verticalSizeClass: .regular
        ))
        // Plus and Pro Max iPhones in landscape keep their expanded hero.
        XCTAssertFalse(PhoneDetailHeroLayout.usesCenteredColumn(
            isPhoneIdiom: true, horizontalSizeClass: .regular, verticalSizeClass: .compact
        ))
        // Smaller iPhones in landscape.
        XCTAssertFalse(PhoneDetailHeroLayout.usesCenteredColumn(
            isPhoneIdiom: true, horizontalSizeClass: .compact, verticalSizeClass: .compact
        ))
        // Other iPad pages and iPhone apps on a Mac keep their original layouts.
        XCTAssertFalse(PhoneDetailHeroLayout.usesCenteredColumn(
            isPhoneIdiom: false, horizontalSizeClass: .regular, verticalSizeClass: .regular
        ))
        XCTAssertFalse(PhoneDetailHeroLayout.usesCenteredColumn(
            isPhoneIdiom: false, horizontalSizeClass: .compact, verticalSizeClass: .regular
        ))
    }

    func testColumnIsAtMost520PointsAndKeepsThePageGutters() {
        // The open Duo's 669pt page leaves room for the full column.
        XCTAssertEqual(PhoneDetailHeroLayout.centeredColumnWidth(forPageWidth: 669), 520)
        // A narrower page keeps its side padding instead.
        XCTAssertEqual(
            PhoneDetailHeroLayout.centeredColumnWidth(forPageWidth: 500),
            500 - 2 * SiloTheme.safePadding
        )
        // Before the page is measured the column is not collapsed to nothing.
        XCTAssertEqual(PhoneDetailHeroLayout.centeredColumnWidth(forPageWidth: 0), 520)
    }

    func testOpenDuoShowsMoreArtworkAndKeepsActionsOnScreen() {
        let height = PhoneDetailHeroLayout.centeredArtworkHeight(forWidth: 669, duoPortrait: true)
        XCTAssertGreaterThan(height, 951 / 2)
        XCTAssertLessThan(height + 290, 951)
        XCTAssertEqual(PhoneDetailHeroLayout.centeredArtworkHeight(forWidth: 0, duoPortrait: true), height)
    }

    func testPadArtworkLeavesTheTitleAndActionsOnTheFirstScreen() {
        let height = PhoneDetailHeroLayout.centeredArtworkHeight(forWidth: 669, duoPortrait: false)
        // Shorter than the compact hero's artwork at the same width, which
        // would push Play below the middle of the 951pt window.
        XCTAssertLessThan(height, PhoneDetailHeroLayout.compactArtworkHeight(forWidth: 669))
        XCTAssertLessThanOrEqual(height, 951 / 2)
    }

    func testEpisodeGridFillsThePageInTwoColumns() {
        let layout = PhoneEpisodeStackLayout(style: .grid, width: 669)
        XCTAssertEqual(layout.columns, 2)
        let used = CGFloat(layout.columns) * layout.cardWidth + layout.spacing + 2 * SiloTheme.safePadding
        // The two cards and the gutters span the page to within two points.
        XCTAssertLessThanOrEqual(used, 669)
        XCTAssertGreaterThanOrEqual(used, 667)
    }

    func testPadEpisodeGridAdaptsToTheAvailableWidth() {
        for (width, count) in [(CGFloat(834), 3), (1024, 4)] {
            let layout = PhoneEpisodeStackLayout(style: .grid, width: width, isPadVideo: true)
            XCTAssertEqual(layout.columns, count)
            let used = CGFloat(count) * layout.cardWidth + CGFloat(count - 1) * layout.spacing + 2 * SiloTheme.safePadding
            XCTAssertLessThanOrEqual(used, width)
            XCTAssertGreaterThan(used, width - CGFloat(count))
        }
    }

    func testEpisodeListRowsUseAFixedStill() {
        let layout = PhoneEpisodeStackLayout(style: .list, width: 382)
        XCTAssertEqual(layout.columns, 1)
        XCTAssertEqual(layout.cardWidth, PhoneEpisodeStackLayout.rowStillWidth)
    }

    func testFoldedDuoArtworkLeavesRoomForTheOverview() {
        // The folded cover screen is 678pt tall; the title block, Play and
        // the actions need about 290pt under the artwork.
        let full = PhoneDetailHeroLayout.compactArtworkHeight(forWidth: 466)
        XCTAssertLessThanOrEqual(PhoneDetailHeroLayout.foldedDuoArtworkHeight(fullHeight: full, style: .backdrop), 340)
        // A page that already asked for shorter artwork keeps it.
        XCTAssertEqual(PhoneDetailHeroLayout.foldedDuoArtworkHeight(fullHeight: 250, style: .backdrop), 250)
    }

    /// Tent Mode leaves 432pt above the home indicator; the title block and
    /// Play need about 145pt under the artwork.
    func testDuoCoverLandscapeKeepsPlayOnTheFirstScreen() {
        let full = PhoneDetailHeroLayout.compactArtworkHeight(forWidth: 594)
        let artwork = PhoneDetailHeroLayout.foldedDuoArtworkHeight(
            fullHeight: full, style: .backdrop, verticalSizeClass: .compact
        )
        XCTAssertLessThanOrEqual(artwork + 145, 432)
    }

    /// A book cover stands above its title; the shorter band would overlap them.
    func testFoldedDuoKeepsBookCoverArtworkFullHeight() {
        let full = PhoneDetailHeroLayout.compactArtworkHeight(forWidth: 466)
        let cover = PhoneDetailArtworkStyle.cover(aspectRatio: 1, placeholderSymbol: "book")
        XCTAssertEqual(PhoneDetailHeroLayout.foldedDuoArtworkHeight(fullHeight: full, style: cover), full)
    }
}
#endif
