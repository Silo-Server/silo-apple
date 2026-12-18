import SwiftUI
import XCTest
@testable import Silo

/// Card overlay badges follow both the card's size and the viewer's text size.
final class OverlayScaleTests: XCTestCase {
    func testPosterBadgesScaleWithTheCardWidth() {
        let reference = CardOverlays.posterReferenceWidth
        XCTAssertEqual(OverlayScale.cardScale(cardWidth: reference, variant: .poster, posterSize: .standard), 1)
        XCTAssertEqual(OverlayScale.cardScale(cardWidth: reference * 1.2, variant: .poster, posterSize: .standard), 1.2, accuracy: 0.0001)
        // The width already carries the card-size setting; it is not applied twice.
        XCTAssertEqual(OverlayScale.cardScale(cardWidth: reference, variant: .poster, posterSize: .large), 1)
    }

    func testWideBadgesFollowTheCardSizeSetting() {
        for size in CardPosterSize.allCases {
            XCTAssertEqual(OverlayScale.cardScale(cardWidth: 999, variant: .wide, posterSize: size), size.scale)
        }
    }

    func testTextSizeGrowsBadgesWithinTheCap() {
        XCTAssertEqual(OverlayScale.textFactor(.large), 1, accuracy: 0.0001)
        // Smaller text never shrinks a badge.
        XCTAssertEqual(OverlayScale.textFactor(.xSmall), 1, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(OverlayScale.textFactor(.accessibility5), OverlayScale.maxTextFactor)

        let sizes = DynamicTypeSize.allCases
        let factors = sizes.map(OverlayScale.textFactor)
        XCTAssertEqual(factors, factors.sorted(), "a larger text size never draws smaller badges")

        #if os(iOS)
        XCTAssertGreaterThan(OverlayScale.textFactor(.xxLarge), 1)
        XCTAssertEqual(OverlayScale.textFactor(.accessibility5), OverlayScale.maxTextFactor, accuracy: 0.0001)
        #else
        // tvOS and macOS have no text-size setting.
        XCTAssertEqual(Set(factors), [1])
        #endif
    }

    func testWatchStatusFollowsArtworkSize() {
        func poster(_ width: CGFloat) -> [CGFloat] {
            let metrics = WatchStatusMetrics(
                artwork: CGSize(width: width, height: width * 1.5),
                variant: .poster, dynamicTypeSize: .large
            )
            return [metrics.checkDiameter, metrics.countHeight, metrics.fontSize, metrics.inset]
        }

        #if os(tvOS)
        XCTAssertEqual(poster(176), [24, 34, 23, 8]) // Dense row
        XCTAssertEqual(poster(260), [26, 36, 23, 12])
        XCTAssertEqual(poster(312), [30, 40, 26, 12])
        #else
        XCTAssertEqual(poster(117), [16, 20, 11, 5]) // Five across in Duo search
        XCTAssertEqual(poster(140), [16, 20, 12, 6]) // Phone and folded Duo
        XCTAssertEqual(poster(152), [17, 21, 13, 7]) // Open portrait
        XCTAssertEqual(poster(158), [17, 22, 13, 7]) // Open landscape
        XCTAssertEqual(poster(216), [20, 24, 13, 9])
        #endif
    }

    func testWideChecksFollowTheHeightOfTheStill() {
        func diameter(_ width: CGFloat, _ height: CGFloat) -> CGFloat {
            WatchStatusMetrics(
                artwork: CGSize(width: width, height: height),
                variant: .wide, dynamicTypeSize: .large
            ).checkDiameter
        }

        #if os(tvOS)
        XCTAssertEqual(diameter(360, 200), 25)
        XCTAssertEqual(diameter(432, 240), 30)
        #else
        XCTAssertEqual(diameter(256, 144), 18)
        XCTAssertEqual(diameter(276, 155), 19)
        XCTAssertEqual(diameter(288, 162), 20)
        #endif
    }

    #if os(iOS)
    func testLargerTextAppliesAfterTheWatchStatusLimits() {
        let metrics = WatchStatusMetrics(
            artwork: CGSize(width: 116, height: 174),
            variant: .poster, dynamicTypeSize: .accessibility3
        )
        XCTAssertEqual(metrics.fontSize, 11 * OverlayScale.maxTextFactor, accuracy: 0.001)
        XCTAssertEqual(metrics.checkDiameter, 16 * OverlayScale.maxTextFactor, accuracy: 0.001)
    }
    #endif

    func testTheScaleIsTheCardScaleTimesTheTextFactor() {
        let width = CardOverlays.posterReferenceWidth * 0.8
        let value = OverlayScale.value(cardWidth: width, variant: .poster, posterSize: .standard, dynamicTypeSize: .xxxLarge)
        XCTAssertEqual(value, 0.8 * OverlayScale.textFactor(.xxxLarge), accuracy: 0.0001)
    }
}
