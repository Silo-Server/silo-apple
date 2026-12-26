import Foundation
import XCTest
@testable import Silo

/// A download starts only when it fits and leaves the device room to work.
final class DownloadSpaceTests: XCTestCase {
    private let gb: Int64 = 1_000_000_000

    private func space(total: Int64, free: Int64) -> DownloadSpace {
        DownloadSpace(total: total * gb, available: free * gb)
    }

    func testKeepsATenthFreeWithinBounds() {
        XCTAssertEqual(space(total: 32, free: 0).reserve, 5 * gb)
        XCTAssertEqual(space(total: 128, free: 0).reserve, 12_800_000_000)
        XCTAssertEqual(space(total: 1_000, free: 0).reserve, 20 * gb)
    }

    func testFileMustLeaveTheReserveFree() {
        let iPhone = space(total: 128, free: 20)
        XCTAssertTrue(iPhone.fits(expected: 7 * gb))
        XCTAssertFalse(iPhone.fits(expected: 8 * gb))
        // Only the rest of a transfer still needs room.
        XCTAssertTrue(iPhone.fits(expected: 8 * gb, received: 2 * gb))
    }

    /// The iPad of #1550: nothing starts once it is nearly full, whatever the
    /// size, known or not.
    func testNearlyFullDeviceTakesNothing() {
        let iPad = space(total: 64, free: 6)
        XCTAssertFalse(iPad.fits(expected: 0))
        XCTAssertFalse(iPad.fits(expected: gb))
    }

    /// A dash would read as an unknown size.
    func testFullDeviceSaysZeroIsFree() {
        XCTAssertEqual(space(total: 64, free: 0).availableText, LocaleFormat.bytes(0))
    }

    #if !os(tvOS)
    func testWarningSaysWhetherTheFileHasRoom() throws {
        let estimate = try XCTUnwrap(DownloadSizeEstimate.estimate(fileSizes: [8 * gb]))
        XCTAssertEqual(estimate.warning(space: space(total: 128, free: 100))?.hasRoom, true)
        XCTAssertEqual(estimate.warning(space: space(total: 128, free: 15))?.hasRoom, false)
        XCTAssertEqual(estimate.warning(space: space(total: 128, free: 4))?.hasRoom, false)
        // An unreadable volume says nothing about room.
        XCTAssertEqual(estimate.warning(space: nil)?.hasRoom, true)
        let small = try XCTUnwrap(DownloadSizeEstimate.estimate(fileSizes: [gb]))
        XCTAssertNil(small.warning(space: space(total: 128, free: 100)))
    }
    #endif
}
