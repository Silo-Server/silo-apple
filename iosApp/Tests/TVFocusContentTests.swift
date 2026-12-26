#if os(tvOS)
import SwiftUI
import XCTest
@testable import Silo

@MainActor
final class TVFocusContentTests: XCTestCase {
    func testMovingFocusOnlyInvalidatesTheOldAndNewCards() {
        let inputs = TVFocusInputs()
        func cards(focus: Int?) -> [TVFocusContent<Locale, Text>] {
            (0..<3).map { (index: Int) in
                TVFocusContent(inputs: inputs, context: Locale(identifier: "en"), isFocused: index == focus) {
                    Text(verbatim: "Card \(index)")
                }
            }
        }

        let before = cards(focus: 0)
        let after = cards(focus: 1)
        XCTAssertNotEqual(before[0], after[0])
        XCTAssertNotEqual(before[1], after[1])
        XCTAssertEqual(before[2], after[2])
        XCTAssertNotEqual(after[1], cards(focus: nil)[1])
    }

    func testParentAndLocaleChangesInvalidateAFocusedCard() {
        let inputs = TVFocusInputs()
        let english = Locale(identifier: "en")
        let card = TVFocusContent(inputs: inputs, context: english, isFocused: true) { Text("Title") }
        let refreshed = TVFocusContent(inputs: TVFocusInputs(), context: english, isFocused: true) { Text("Title") }
        let localized = TVFocusContent(inputs: inputs, context: Locale(identifier: "fr"), isFocused: true) { Text("Titre") }

        XCTAssertNotEqual(card, refreshed)
        XCTAssertNotEqual(card, localized)
    }

    @Observable final class Preferences {
        var width: CGFloat = 40
    }

    func testAnEqualContainerKeepsObservingItsControls() async throws {
        let preferences = Preferences()
        let pane = TVFocusContent(inputs: TVFocusInputs(), context: "playback") {
            Color.white.frame(width: preferences.width, height: 10)
        }
        let renderer = ImageRenderer(content: pane.equatable())
        XCTAssertEqual(try XCTUnwrap(renderer.cgImage).width, 40)

        let invalidated = expectation(description: "The control picked up the new preference")
        let observation = renderer.objectWillChange.first().sink { invalidated.fulfill() }
        defer { observation.cancel() }
        preferences.width = 60
        await fulfillment(of: [invalidated], timeout: 2)
        XCTAssertEqual(try XCTUnwrap(renderer.cgImage).width, 60)
    }
}
#endif
