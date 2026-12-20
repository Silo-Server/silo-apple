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

    /// The membership leaves with one read; the passkey removal arrives with a later one.
    private func departedFixture(session: Bool, legacy: Bool = false) throws -> (SyncVault, SyncSigningKey, String) {
        var state = try SyncVault.fresh()
        let person = try SyncSigningKey.generate()
        let now = SyncPlatform.now
        func member(_ id: String) -> SyncJSON {
            ["account_id": id, "role": "admin", "added_at": now,
             "person_key": person.seed.syncEncoded, "person_public_key": person.commitment.syncEncoded]
        }
        var list = try state.list
        list["servers"] = [["server_id": "s", "name": "Example", "sign_in": "key", "added_at": now,
                            "addresses": [["url": "https://example.org", "source": "reached", "seen_at": now]],
                            "accounts": [member("a"), member("b")]] as SyncJSON]
        try state.adopt(list, remote: nil)
        state.keys["s/a"] = try SyncDeviceKey()

        var left = list
        var rows = try left.syncObjects("servers")
        rows[0]["accounts"] = try rows[0].syncObjects("accounts").filter { $0["account_id"] as? String != "a" }
        left["servers"] = rows
        var removed = left.mergeMap("removed")
        removed["accounts"] = [["id": "s/a", "at": SyncPlatform.now]]
        left["removed"] = removed
        try state.adopt(left, remote: nil)
        XCTAssertNil(state.passkeyRetirements)
        let key = try XCTUnwrap(state.departures?.keys.first)
        var work = try XCTUnwrap(state.departures?[key])
        let scope = try XCTUnwrap(work.approvalScope)
        XCTAssertEqual(scope, SyncApprovalMembership(server: "s", account: "a", serverJoin: now, join: now,
                                                     commitment: person.commitment.syncEncoded))
        work.access = session ? "synthetic-access" : nil
        work.refresh = nil
        if legacy { work.approvalScope = nil }
        state.departures?[key] = work
        state = try SyncVault.decode(JSONEncoder().encode(state))

        let credential = try Data.syncRandom(20).syncEncoded
        var later = left
        removed = later.mergeMap("removed")
        removed["openers"] = [["id": "passkey/" + credential, "at": SyncPlatform.now]]
        later["removed"] = removed
        try state.adopt(later, remote: nil)
        return (state, person, credential)
    }

    func testAPasskeyRemovedAfterTheMembershipLeftIsRetiredByItsDeparture() throws {
        let (state, person, credential) = try departedFixture(session: true)
        let tasks = try XCTUnwrap(state.passkeyRetirements)
        XCTAssertEqual(Set(tasks.map(\.account)), ["a", "b"])
        let departed = try XCTUnwrap(tasks.first { $0.account == "a" })
        XCTAssertEqual(departed.credential, credential)
        XCTAssertEqual(departed.personKid, person.kid)
        // The departure that holds the session is the one that retires it, before it signs out.
        let work = try XCTUnwrap(state.departures?.values.first)
        XCTAssertTrue(departed.covers(work.account))
        // Seen once, queued once.
        var again = state
        try again.adopt(again.list, remote: nil)
        XCTAssertEqual(again.passkeyRetirements, state.passkeyRetirements)
    }

    func testADepartureWithoutItsSessionOrScopeQueuesNothingNew() throws {
        for (session, legacy) in [(false, false), (true, true)] {
            let (state, _, _) = try departedFixture(session: session, legacy: legacy)
            XCTAssertEqual(state.passkeyRetirements?.map(\.account), ["b"])
        }
    }

    func testALegacyDepartureStillDecodes() throws {
        let (state, _, _) = try departedFixture(session: true)
        let work = try XCTUnwrap(state.departures?.values.first)
        var object = try JSONEncoder().encode(work).syncObject
        object["approvalScope"] = nil
        let legacy = try JSONDecoder().decode(SyncDeparture.self, from: object.syncData)
        XCTAssertNil(legacy.approvalScope)
        XCTAssertEqual(legacy.id, work.id)
    }
}
#endif
