import XCTest
@testable import Silo

final class DiagnosticsDestinationPolicyTests: XCTestCase {
    func testForkPolicyIgnoresStoredHostedSelection() throws {
        let name = "diagnostics-policy-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        defaults.set("hosted", forKey: "diagnostics.destination.v1")
        let store = DiagnosticsDestinationStore(defaults: defaults, allowHosted: false)

        XCTAssertEqual(store.selectedDestination, .selfHosted)
        XCTAssertNil(store.explicitChoice)
        store.select(.hosted)
        XCTAssertEqual(store.selectedDestination, .selfHosted)
    }

    func testHostedImplementationRemainsAvailableToExplicitConsumers() throws {
        let name = "diagnostics-policy-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        defaults.set("hosted", forKey: "diagnostics.destination.v1")
        let store = DiagnosticsDestinationStore(defaults: defaults)

        XCTAssertEqual(store.selectedDestination, .hosted)
    }
}
