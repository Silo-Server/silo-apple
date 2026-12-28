import XCTest
@testable import Silo

final class HeroBackdropPaletteTests: XCTestCase {
    @MainActor
    func testTintSurvivesCacheChurnAndInvalidHashes() throws {
        let hash = "1QcSHQRnh493V4dIh4eXh1h4kJUI"
        let expected = try XCTUnwrap(HeroBackdropPalette.tintColor(forThumbhash: hash))
        for i in 0..<1024 {
            XCTAssertNil(HeroBackdropPalette.tintColor(forThumbhash: "invalid!\(i)"))
        }
        XCTAssertNil(HeroBackdropPalette.tintColor(forThumbhash: nil))
        XCTAssertEqual(HeroBackdropPalette.tintColor(forThumbhash: hash), expected)
    }

    func testDarkBlueAudioCoverProducesALegibleControlAccent() {
        let blue = HeroBackdropPalette.RGB(r: 0, g: 0, b: 0.05)
        let accent = blue.boostedForAudioAccent()
        XCTAssertGreaterThanOrEqual(accent.luminance, 0.6)
        XCTAssertGreaterThan(accent.b, accent.r)
    }

    private typealias RGB = HeroBackdropPalette.RGB

    func testAccentPicksTheVividHueOverALargerMutedArea() throws {
        // Mostly dusky blue sky with a small, saturated orange fire.
        let sky = Array(repeating: RGB(r: 0.20, g: 0.26, b: 0.36), count: 90)
        let fire = Array(repeating: RGB(r: 0.95, g: 0.45, b: 0.10), count: 10)

        let tints = try XCTUnwrap(HeroBackdropPalette.sample(pixels: sky + fire))

        XCTAssertGreaterThan(tints.accent.r, tints.accent.b)
        XCTAssertLessThan(tints.base.r, tints.base.b)
    }

    func testGrayscaleArtFallsBackToTheBaseForTheAccent() throws {
        let pixels = (0..<100).map { index in
            let value = Double(index) / 100
            return RGB(r: value, g: value, b: value)
        }

        let tints = try XCTUnwrap(HeroBackdropPalette.sample(pixels: pixels))

        XCTAssertEqual(tints.accent, tints.base)
    }

    func testShadowStaysDarkerThanTheBase() throws {
        let pixels = (0..<100).map { index in
            let value = Double(index) / 100
            return RGB(r: value, g: value * 0.8, b: value * 0.6)
        }

        let tints = try XCTUnwrap(HeroBackdropPalette.sample(pixels: pixels))

        XCTAssertLessThan(tints.shadow.luminance, tints.base.luminance)
        XCTAssertGreaterThan(tints.shadow.luminance, 0)
    }

    func testEachCornerTakesItsColorFromTheSameQuarterOfTheArt() throws {
        // 4 × 4 art: red top-left, blue top-right, orange bottom-left,
        // purple bottom-right, each quarter with a little gray mixed in.
        let red = RGB(r: 0.8, g: 0.1, b: 0.1)
        let blue = RGB(r: 0.1, g: 0.2, b: 0.8)
        let orange = RGB(r: 0.9, g: 0.5, b: 0.1)
        let purple = RGB(r: 0.5, g: 0.1, b: 0.7)
        let gray = RGB(r: 0.4, g: 0.4, b: 0.4)
        let pixels = [
            red, gray, blue, blue,
            red, red, gray, blue,
            orange, orange, purple, gray,
            gray, orange, purple, purple,
        ]

        let corners = try XCTUnwrap(HeroBackdropPalette.sampleCorners(pixels: pixels, width: 4, height: 4))

        XCTAssertEqual(corners.topLeading.hsv.hue, red.hsv.hue, accuracy: 0.02)
        XCTAssertEqual(corners.topTrailing.hsv.hue, blue.hsv.hue, accuracy: 0.02)
        XCTAssertEqual(corners.bottomLeading.hsv.hue, orange.hsv.hue, accuracy: 0.02)
        XCTAssertEqual(corners.bottomTrailing.hsv.hue, purple.hsv.hue, accuracy: 0.02)
    }

    func testGrayArtGivesGrayCorners() throws {
        let pixels = (0..<16).map { index in
            let value = 0.2 + Double(index) / 30
            return RGB(r: value, g: value, b: value)
        }

        let corners = try XCTUnwrap(HeroBackdropPalette.sampleCorners(pixels: pixels, width: 4, height: 4))

        for corner in [corners.topLeading, corners.topTrailing, corners.bottomTrailing, corners.bottomLeading] {
            XCTAssertEqual(corner.hsv.saturation, 0, accuracy: 0.001)
        }
    }

    func testBrightArtIsDimmedForTheDarkTheme() throws {
        let pixels = Array(repeating: RGB(r: 0.9, g: 0.9, b: 0.85), count: 16)

        let tints = try XCTUnwrap(HeroBackdropPalette.sample(pixels: pixels))

        XCTAssertEqual(tints.base.luminance, 0.22, accuracy: 0.001)
    }
}
