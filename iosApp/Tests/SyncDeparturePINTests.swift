#if !os(tvOS)
import XCTest
@testable import Silo

/// A departing admin membership whose passkey retirement needs the main
/// profile PIN waits, keeps its session, and offers a PIN retry.
@MainActor
final class SyncDeparturePINTests: XCTestCase {
    private func store(departing ids: [String]) throws -> (SyncStore, [SyncDeparture]) {
        var state = try SyncVault.fresh()
        let now = SyncPlatform.now
        let server: SyncJSON = ["server_id": "s", "name": "Example", "sign_in": "key", "added_at": now,
                                "addresses": [["url": "https://example.org", "source": "reached", "seen_at": now]],
                                "accounts": ids.map { ["account_id": $0, "role": "admin", "added_at": now] as SyncJSON }]
        let departures = try SyncAccount.all([server]).map {
            SyncDeparture(account: $0, epoch: UUID(), bindings: [], keys: [], own: "")
        }
        state.departures = Dictionary(uniqueKeysWithValues: departures.map { ($0.id, $0) })
        return (SyncStore(vault: state, persist: { _ in }), departures)
    }

    func testOnlyAPINBlockedDepartureOffersThePINRetry() throws {
        let (store, departures) = try store(departing: ["a", "b"])
        store.departurePINRequired.insert(departures[0].id)
        let items = store.attention.filter { $0.id.hasPrefix("sign-out/") }
        let blocked = try XCTUnwrap(items.first { $0.id == "sign-out/" + departures[0].account.id })
        let other = try XCTUnwrap(items.first { $0.id == "sign-out/" + departures[1].account.id })
        XCTAssertEqual(blocked.pinScope, departures[0].id)
        XCTAssertNil(other.pinScope)
        XCTAssertEqual(store.departureRequiringPIN(departures[0].account), departures[0].id)
        XCTAssertNil(store.departureRequiringPIN(departures[1].account))
    }

    func testAFinishedDepartureNoLongerAsksForAPIN() throws {
        let (store, departures) = try store(departing: ["a"])
        store.departurePINRequired.insert(departures[0].id)
        var state = try XCTUnwrap(store.vault)
        state.departures = nil
        try store.save(state)
        XCTAssertNil(store.departureRequiringPIN(departures[0].account))
        XCTAssertTrue(store.attention.allSatisfy { $0.pinScope == nil })
    }

    func testARetryNeedsAnEnteredPINAndAnOutstandingDeparture() async throws {
        let (store, departures) = try store(departing: ["a"])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let before = try encoder.encode(try XCTUnwrap(store.vault))
        for (account, pin) in [(departures[0].id, "1234"), (departures[0].id, ""), (departures[0].account.id, "1234")] {
            if pin.isEmpty { store.departurePINRequired.insert(departures[0].id) }
            do {
                try await store.retryDeparture(scope: account, pin: pin)
                XCTFail("nothing to retry for \(account)")
            } catch {
                XCTAssertEqual(error as? SyncFailure, .changed)
            }
        }
        // The departure and its session stay queued, and no PIN was written anywhere.
        let after = try encoder.encode(try XCTUnwrap(store.vault))
        XCTAssertEqual(after, before)
        XCTAssertNotNil(store.vault?.departures?[departures[0].id])
    }
}
#endif
