import XCTest
@testable import Silo

@MainActor
final class ExperimentalFeaturesTests: XCTestCase {
    func testAStoredChoiceOverridesTheDefault() throws {
        let suiteName = "experimental-features-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let features = ExperimentalFeatures(defaults: defaults)
        XCTAssertTrue(features.isEnabled(.watchParty))

        features.setEnabled(.watchParty, false)
        XCTAssertFalse(ExperimentalFeatures(defaults: defaults).isEnabled(.watchParty))

        features.setEnabled(.watchParty, true)
        XCTAssertTrue(ExperimentalFeatures(defaults: defaults).isEnabled(.watchParty))
    }
}
