#if !os(tvOS)
import CryptoKit
import XCTest
@testable import Silo

final class SyncAccountReviewTests: XCTestCase {
    func testCapacityAllowsRevocationButRejectsAnEditThatWouldPreventIt() throws {
        var list = try SyncVault.fresh().list
        let time = "2026-01-02T03:04:05.000Z"
        let ids = (0..<7000).map { (Data(count: 8) + Data.syncBE(UInt64($0))).syncEncoded }
        list["servers"] = [["server_id": "s", "accounts": [["account_id": "a", "retired_person_key_ids": ids]]]] as [SyncJSON]
        list["devices"] = [["id": "phone", "kind": "phone", "added_at": time]]
        list["padding"] = String(repeating: "a", count: 725_000)
        XCTAssertNoThrow(try SyncListCodec.pad(list.syncData))
        XCTAssertThrowsError(try SyncListCodec.admitted(list)) { XCTAssertEqual($0 as? SyncFailure, .tooLarge) }
        XCTAssertNoThrow(try SyncListCodec.admitted(list, revoking: true))
    }

    func testAccountLabelSeparatesOnlyNonemptyNames() throws {
        let origin = "https://example.org"
        XCTAssertEqual(SyncAccount.label(username: nil, server: origin), origin)
        XCTAssertEqual(SyncAccount.label(username: " \n ", server: origin), origin)
        XCTAssertEqual(SyncAccount.label(username: "sam", server: origin), "sam · https://example.org")
        let row = try SyncAccount(server: ["server_id": "s", "name": "", "addresses": [SyncJSON]()],
                                  account: ["account_id": "a", "name": "sam", "added_at": "2026-01-02T03:04:05Z"])
        XCTAssertEqual(row.displayLabel, "sam · s")
    }

    func testReviewComparesMicrosecondsAndDistinguishesMissingTime() throws {
        let check = SyncAccountReview.Reason.check
        let saved = "2026-01-02T03:04:05.123000Z"
        XCTAssertNil(try check(saved, "2026-01-02T03:04:05.123Z", true))
        XCTAssertEqual(try check(saved, "2026-01-02T03:04:05.123001Z", false), .reused)
        XCTAssertEqual(try check(nil, saved, true), .uncertain)
        XCTAssertEqual(try check(saved, nil, true), .uncertain)
        XCTAssertNil(try check(nil, saved, false))
        XCTAssertThrowsError(try check(saved, "malformed", true))
    }

    @MainActor
    func testReplacementExcludesStaleProfileChoiceAndRetiresPersonKey() throws {
        let old = "2026-01-02T03:04:05.000Z"
        let now = "2026-01-02T03:05:05.000Z"
        let key = P256.Signing.PrivateKey()
        let account: SyncJSON = [
            "account_id": "a", "added_at": old, "uses_profiles": true, "profile_selection": ["p"],
            "person_key": key.rawRepresentation.syncEncoded, "person_public_key": key.publicKey.x963Representation.syncEncoded
        ]
        let server: SyncJSON = ["server_id": "s", "added_at": old, "addresses": [SyncJSON](), "accounts": [account]]
        let prior = try SyncAccount(server: server, account: account)
        var stale = try SyncVault.fresh().list
        stale["servers"] = [server]
        var updated = stale
        let fresh = P256.Signing.PrivateKey()
        let fields: SyncJSON = [
            "account_id": "a", "name": "New member", "person_key": fresh.rawRepresentation.syncEncoded,
            "person_public_key": fresh.publicKey.x963Representation.syncEncoded
        ]
        let patch: SyncJSON = [
            "server_id": "s", "address": "https://example.org", "at": now, "prior": old, "replace": true,
            "reviewed": try JSONEncoder().encode(prior).syncEncoded, "fields": fields, "kid": Data(count: 16).syncEncoded
        ]
        try SyncStore.applyAccount(patch, list: &updated, device: "test")
        try SyncStore.applyAccount(patch, list: &updated, device: "test")
        let merged = try SyncMerge.combine(local: updated, remote: stale)
        let row = try XCTUnwrap(merged.mergeRows("servers").first?.mergeRows("accounts").first)
        XCTAssertEqual(row["added_at"] as? String, now)
        XCTAssertNil(row["uses_profiles"])
        XCTAssertNil(row["profile_selection"])
        XCTAssertEqual(row["person_key"] as? String, fresh.rawRepresentation.syncEncoded)
        XCTAssertEqual(row["name"] as? String, "New member")
        XCTAssertEqual(row.mergeStrings("retired_person_key_ids"), [key.publicKey.x963Representation.syncHash.prefix(16).syncEncoded])
        XCTAssertThrowsError(try SyncStore.replaceMembership(prior, in: &updated, at: now))

        var same = stale
        try SyncStore.refreshMembership(prior, in: &same, at: now)
        let retained = try XCTUnwrap(same.mergeRows("servers").first?.mergeRows("accounts").first)
        XCTAssertEqual(retained["added_at"] as? String, old)
        XCTAssertEqual(retained["uses_profiles"] as? Bool, true)
        XCTAssertEqual(retained.mergeStrings("profile_selection"), ["p"])
        XCTAssertNil(retained["person_key"])
        XCTAssertEqual(retained.mergeStrings("retired_person_key_ids"), row.mergeStrings("retired_person_key_ids"))
    }
}
#endif
