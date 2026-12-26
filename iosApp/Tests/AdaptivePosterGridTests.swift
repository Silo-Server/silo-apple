import SwiftUI
import XCTest
@testable import Silo

final class AdaptivePosterGridTests: XCTestCase {
    private let minimum = AdaptiveColumns.tabletMinimumPosterWidth
    private let spacing = AdaptiveColumns.tabletPosterSpacing

    private func fit(_ width: CGFloat, minimum: CGFloat? = nil) -> AdaptiveColumns.PosterGridFit? {
        AdaptiveColumns.widthFittedPosters(
            containerWidth: width,
            minimumCardWidth: minimum ?? self.minimum,
            spacing: spacing
        )
    }

    /// iPad Pro 11" portrait: 834pt less the grid's 16pt side padding.
    func testPortraitTabletFillsFiveColumns() throws {
        let fit = try XCTUnwrap(fit(802))
        XCTAssertEqual(fit.columnCount, 5)
        XCTAssertEqual(fit.cardWidth, 150.8, accuracy: 0.01)
    }

    /// iPad Pro 11" landscape gains columns rather than wider gaps.
    func testLandscapeTabletAddsColumns() throws {
        let fit = try XCTUnwrap(fit(1_178))
        XCTAssertEqual(fit.columnCount, 7)
        XCTAssertEqual(fit.cardWidth, (1_178 - 6 * spacing) / 7, accuracy: 0.01)
    }

    /// A Slide Over pane is narrower than two minimum cards; it still gets
    /// two columns, slightly under the minimum, rather than one huge poster.
    func testNarrowPaneKeepsTwoColumns() throws {
        let fit = try XCTUnwrap(fit(288))
        XCTAssertEqual(fit.columnCount, 2)
        XCTAssertEqual(fit.cardWidth, 138, accuracy: 0.01)
    }

    func testLargeCardPreferenceUsesFewerWiderColumns() throws {
        let fit = try XCTUnwrap(fit(802, minimum: minimum * CardPosterSize.large.scale))
        XCTAssertEqual(fit.columnCount, 4)
        XCTAssertEqual(fit.cardWidth, 191.5, accuracy: 0.01)
    }

    func testUnmeasuredContainerHasNoFit() {
        XCTAssertNil(fit(0))
    }

    /// Every iPhone keeps its three-up grid in portrait, the only orientation
    /// phone browsing allows: SE, 17 Pro Max, and the iPhone Duo's outer
    /// display, each less 16pt side padding.
    func testPhoneWidthsKeepThreeUpGrid() {
        for screenWidth: CGFloat in [375, 440, 466] {
            XCTAssertNil(
                AdaptiveColumns.widePhonePosterFit(
                    containerWidth: screenWidth - 32, posterSize: .standard, verticalSizeClass: .regular
                ),
                "width \(screenWidth)"
            )
        }
    }

    /// An iPhone turned to landscape for the player rotates the grids beneath
    /// it too. Wide but compact height, they keep three-up.
    func testLandscapeIPhoneGridKeepsThreeUp() {
        XCTAssertNil(AdaptiveColumns.widePhonePosterFit(
            containerWidth: 956 - 124 - 32, posterSize: .standard, verticalSizeClass: .compact
        ))
    }

    /// The iPhone Duo browses in landscape on its cover display (Tent Mode):
    /// four posters fill the 562pt beside its status column.
    func testDuoCoverLandscapeFitsFourPosters() throws {
        let fit = try XCTUnwrap(AdaptiveColumns.widePhonePosterFit(
            containerWidth: 562, posterSize: .standard, verticalSizeClass: .compact, hasHinge: true
        ))
        XCTAssertEqual(fit.columnCount, 4)
        XCTAssertGreaterThanOrEqual(fit.cardWidth, AdaptiveColumns.duoCoverMinimumPosterWidth)
    }

    /// The iPhone Duo's inner display is a phone idiom with an iPad-sized
    /// canvas. It fits bold ~150-160pt posters matching the horizontal rails:
    /// four columns in open portrait and five in open landscape.
    func testDuoInnerDisplayFillsRowWithPhoneSizePosters() throws {
        let portrait = try XCTUnwrap(
            AdaptiveColumns.widePhonePosterFit(containerWidth: 637, posterSize: .standard, verticalSizeClass: .regular)
        )
        XCTAssertEqual(portrait.columnCount, 4)
        let landscape = try XCTUnwrap(
            AdaptiveColumns.widePhonePosterFit(containerWidth: 835, posterSize: .standard, verticalSizeClass: .regular)
        )
        XCTAssertEqual(landscape.columnCount, 5)
        for fit in [portrait, landscape] {
            XCTAssertGreaterThanOrEqual(fit.cardWidth, AdaptiveColumns.widePhoneMinimumPosterWidth)
            XCTAssertLessThan(fit.cardWidth, 175)
        }
    }

    /// Narrower regular containers on the Duo inner display drop cleanly to
    /// four or three columns instead of crushing posters below the minimum.
    func testDuoLandscapeLibraryGridBesideSidebarHasFiveColumns() throws {
        let fit = try XCTUnwrap(
            AdaptiveColumns.widePhonePosterFit(containerWidth: 648, posterSize: .standard, verticalSizeClass: .regular)
        )
        XCTAssertEqual(fit.columnCount, 4)
        XCTAssertEqual(fit.cardWidth, 153, accuracy: 0.01)
        let insideInset = try XCTUnwrap(
            AdaptiveColumns.widePhonePosterFit(containerWidth: 564, posterSize: .standard, verticalSizeClass: .regular)
        )
        XCTAssertEqual(insideInset.columnCount, 3)
    }

    #if !os(tvOS)
    /// Compact phones and closed Duo keep `HomeFeedMetrics`'s phone card sizes
    /// (`140pt` posters, `256pt` stills); expanded regular×regular screens
    /// (Open Duo portrait/landscape and iPad) step up smoothly instead of
    /// shrinking below compact phone sizes.
    func testOpenDuoHomeCardWidths() {
        XCTAssertNil(HomeFeedCardWidths.expanded(
            containerSize: CGSize(width: 402, height: 874),
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))
        XCTAssertNil(HomeFeedCardWidths.expanded(
            containerSize: CGSize(width: 466, height: 678),
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))

        let portrait = HomeFeedCardWidths.expanded(
            containerSize: CGSize(width: 669, height: 951),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        )
        XCTAssertEqual(portrait?.still, HomeFeedCardWidths.expandedPortraitStillWidth)
        XCTAssertEqual(portrait?.poster, HomeFeedCardWidths.expandedPortraitPosterWidth)
        XCTAssertGreaterThan(portrait?.still ?? 0, HomeFeedMetrics.stillWidth)
        XCTAssertGreaterThan(portrait?.poster ?? 0, HomeFeedMetrics.posterWidth)

        let landscape = HomeFeedCardWidths.expanded(
            containerSize: CGSize(width: 951, height: 669),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        )
        XCTAssertEqual(landscape?.still, HomeFeedCardWidths.expandedLandscapeStillWidth)
        XCTAssertEqual(landscape?.poster, HomeFeedCardWidths.expandedLandscapePosterWidth)

        let iPad = HomeFeedCardWidths.expanded(
            containerSize: CGSize(width: 1_376, height: 1_032),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        )
        XCTAssertEqual(iPad, landscape)
    }
    #endif

    /// Split View and Stage Manager can size the window to any width. Cards
    /// always fill the row exactly and stay between the minimum and twice it.
    func testEveryWidthFillsTheRowWithoutGaps() throws {
        for width in stride(from: CGFloat(300), through: 1_600, by: 1) {
            let fit = try XCTUnwrap(fit(width))
            let used = CGFloat(fit.columnCount) * fit.cardWidth + CGFloat(fit.columnCount - 1) * spacing
            XCTAssertEqual(used, width, accuracy: 0.001, "width \(width)")
            XCTAssertGreaterThanOrEqual(fit.cardWidth, minimum, "width \(width)")
            XCTAssertLessThan(fit.cardWidth, minimum * 2 + spacing, "width \(width)")
        }
    }

    #if !os(tvOS)
    /// The detail chrome times its backing strip from the same choice the
    /// hero makes, so both must agree on every width.
    func testHeroLayoutChoice() {
        XCTAssertFalse(PhoneDetailHeroLayout.usesExpandedLayout(
            availableWidth: 900, horizontalSizeClass: .compact, verticalSizeClass: .regular
        ))
        XCTAssertTrue(PhoneDetailHeroLayout.usesExpandedLayout(
            availableWidth: 834, horizontalSizeClass: .regular, verticalSizeClass: .regular
        ))
        // Open iPhone Duo portrait (`669pt`) uses the expanded layout so it
        // does not stretch the compact 540pt phone hero.
        XCTAssertTrue(PhoneDetailHeroLayout.usesExpandedLayout(
            availableWidth: 669, horizontalSizeClass: .regular, verticalSizeClass: .regular
        ))
        XCTAssertFalse(PhoneDetailHeroLayout.usesExpandedLayout(
            availableWidth: 600, horizontalSizeClass: .regular, verticalSizeClass: .regular
        ))
        XCTAssertTrue(PhoneDetailHeroLayout.usesExpandedLayout(
            availableWidth: 0, horizontalSizeClass: .regular, verticalSizeClass: .regular
        ))
    }

    func testSplitSidebarWidthClampsBetweenBounds() {
        XCTAssertEqual(PhoneDetailHeroLayout.splitSidebarWidth(forPageWidth: 800), 340)
        XCTAssertEqual(PhoneDetailHeroLayout.splitSidebarWidth(forPageWidth: 951), 951 * 0.37, accuracy: 0.01)
        XCTAssertEqual(PhoneDetailHeroLayout.splitSidebarWidth(forPageWidth: 1_366), 400)
    }

    /// A detail page splits into hero and content panes only where a single
    /// hero-first column would show little more than artwork: the iPhone
    /// Duo's open display in landscape, full-panel or in its compatibility
    /// window. Portrait pages, iPhones, and iPad page sheets keep one column.
    func testDetailPageSplitsOnlyWhenWideAndShort() {
        let split: [CGSize] = [CGSize(width: 951, height: 669), CGSize(width: 830, height: 669)]
        let column: [CGSize] = [
            CGSize(width: 669, height: 951),
            CGSize(width: 440, height: 956),
            CGSize(width: 834, height: 1_150),
            CGSize(width: 1_024, height: 980),
            .zero,
        ]
        for size in split {
            XCTAssertTrue(PhoneDetailHeroLayout.usesSplitLayout(pageSize: size, verticalSizeClass: .regular), "\(size)")
        }
        for size in column {
            XCTAssertFalse(PhoneDetailHeroLayout.usesSplitLayout(pageSize: size, verticalSizeClass: .regular), "\(size)")
        }
    }

    /// An iPhone turned to landscape for the player rotates the detail page
    /// beneath it. That page is wide and short but compact height, and keeps
    /// its single column (and scroll position) rather than splitting.
    func testLandscapeIPhoneUnderThePlayerKeepsOneColumn() {
        let proMaxLandscape = CGSize(width: 956 - 124, height: 440)
        XCTAssertFalse(PhoneDetailHeroLayout.usesSplitLayout(pageSize: proMaxLandscape, verticalSizeClass: .compact))
    }
    #endif
}
