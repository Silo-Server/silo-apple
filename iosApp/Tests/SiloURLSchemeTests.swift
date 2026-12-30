import XCTest
@testable import Silo

final class SiloURLSchemeTests: XCTestCase {
    func testAugerSchemeIsAcceptedAlongsideLegacySchemes() throws {
        XCTAssertTrue(SiloURLScheme.isAppURL(try XCTUnwrap(URL(string: "auger://item/movie"))))
        XCTAssertTrue(SiloURLScheme.isAppURL(try XCTUnwrap(URL(string: "silo://item/movie"))))
        XCTAssertTrue(SiloURLScheme.isAppURL(try XCTUnwrap(URL(string: "continuum://item/movie"))))
    }

    func testCurrentSchemeFollowsThePlatformRegistration() {
        #if os(tvOS)
        XCTAssertEqual(SiloURLScheme.current, "auger")
        #else
        XCTAssertEqual(SiloURLScheme.current, "silo")
        #endif
    }
}
