#if os(macOS)
import AppKit
import XCTest
@testable import Silo

final class MacSubtitleMoveKeyTests: XCTestCase {
    private func input(_ keyCode: UInt16, _ characters: String? = nil, _ modifiers: NSEvent.ModifierFlags = [])
        -> MacSubtitleMoveKeyMonitor.Input? {
        MacSubtitleMoveKeyMonitor.input(keyCode: keyCode, characters: characters, modifiers: modifiers)
    }

    /// No key the player acts on reaches it while subtitles are being moved.
    func testArrowsMoveAndThePlayersOwnKeysAreTaken() {
        // Arrow keys carry these flags on every press.
        XCTAssertEqual(input(123, nil, [.numericPad, .function]), .move(.left))
        XCTAssertEqual(input(126, nil, [.numericPad, .function]), .move(.up))
        XCTAssertEqual(input(53), .done)
        XCTAssertEqual(input(49, " "), .activation)
        XCTAssertEqual(input(3, "f"), .playerShortcut)
        XCTAssertEqual(input(123, nil, .command), .playerShortcut, "previous chapter")
        XCTAssertNil(input(48, "\t"), "Tab still walks the buttons")
        XCTAssertNil(input(12, "q", .command))
    }
}
#endif
