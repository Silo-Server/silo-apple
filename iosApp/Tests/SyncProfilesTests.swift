#if !os(tvOS)
import XCTest
@testable import Silo

final class SyncProfilesTests: XCTestCase {
    private let main = "8d436ffe-8e48-4ec1-b684-8944b2d9b467"
    private let kids = "ce13fff4-6cf7-4a09-b309-32b5130a3e69"

    private func fixture(active: Bool = false) throws -> (SyncAccount, SyncJSON, SyncJSON) {
        var entry: SyncJSON = ["account_id": "7", "added_at": "2026-04-10T01:02:03.000Z"]
        if active { entry["uses_profiles"] = true }
        let server: SyncJSON = ["server_id": "test", "accounts": [entry], "addresses": [SyncJSON]()]
        let account = try SyncAccount(server: server, account: entry)
        let items: [SyncJSON] = [["sync_id": main, "name": "Sam", "settings": ["quality": "3", "local": "1", "reset": ""]],
                                 ["sync_id": kids, "name": "Kids", "is_child": true]]
        let profiles: SyncJSON = ["version": 1, "main": main, "items": items]
        let list: SyncJSON = ["version": 4, "servers": [server], "profiles": profiles, "removed": ["profiles": [SyncJSON]()]]
        let rows: [SyncJSON] = [["id": "9", "name": "Parent", "has_pin": true, "is_primary": true, "sync_id": main],
                                ["id": "10", "name": "Kids", "has_pin": false, "is_primary": false, "sync_id": kids]]
        let held: SyncJSON = ["version": 1, "participating": active, "max_profiles": 2, "edits_token": "",
                              "items": active ? rows : [], "local_only": active ? [] : rows, "deleted_here": [SyncJSON]()]
        return (account, list, held)
    }

    func testReviewKeepsMainAndRequiresConsentAndConfirmedMatches() throws {
        let (account, list, held) = try fixture()
        var draft = try SyncProfiles(account: account, list: list, held: held, excluded: ["local"], review: true)
        XCTAssertThrowsError(try draft.body())
        XCTAssertEqual(draft.available, 0)
        XCTAssertEqual(draft.matches[main], "9")
        draft.matches[kids] = nil
        XCTAssertThrowsError(try draft.prepareChoice())
        draft.matches[kids] = "10"
        try draft.prepareChoice()
        let body = try draft.body()
        XCTAssertEqual(try body.syncObjects("pairs").first?["local_id"] as? String, "10")
        let set = try XCTUnwrap(body["set"] as? SyncJSON)
        XCTAssertEqual(set["intent"] as? String, "join")
        XCTAssertNil(set["items"])
        let first = try XCTUnwrap(set.syncObjects("selected").first)
        XCTAssertEqual(first["settings"] as? [String: Int], ["quality": 3])
        XCTAssertEqual(first["settings_reset"] as? [String], ["reset"])
        draft.selection.remove(main)
        XCTAssertThrowsError(try draft.prepareChoice())
    }

    func testSubsetAndDetachNeverBecomeDeletions() throws {
        let (account, list, held) = try fixture(active: true)
        var draft = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: true)
        draft.selection.remove(kids)
        try draft.prepareChoice()
        let set = try XCTUnwrap(draft.body()["set"] as? SyncJSON)
        XCTAssertNil(set["delete_ids"])
        XCTAssertEqual(try set.syncObjects("selected").map(\.sharedID), [main])
        draft.entry["uses_profiles"] = false
        draft.entry["profile_detach"] = true
        let body = try draft.body()
        let detach = try XCTUnwrap(body["set"] as? SyncJSON)
        XCTAssertEqual(detach["intent"] as? String, "detach")
        XCTAssertTrue(try detach.syncObjects("selected").isEmpty)
        XCTAssertNil(detach["delete_ids"])
        XCTAssertNil(body["pairs"])
    }

    func testDeletionTombstoneAndMembershipGuard() throws {
        let (account, initial, held) = try fixture(active: true)
        var list = initial
        let target = SyncProfilesDeletion.Destination(id: account.id, label: "Test", server: account.server,
            join: account.join, local: "10", offline: false, removed: false, version: 1, token: "")
        let review = SyncProfilesDeletion(id: kids, name: "Kids", picture: "", revision: 4, destinations: [target])
        XCTAssertFalse(review.confirmed("kids"))
        XCTAssertFalse(review.confirmed("Kids "))
        XCTAssertTrue(review.confirmed("Kids"))
        try review.record(in: &list)
        let removed = try XCTUnwrap(list["removed"] as? SyncJSON)
        XCTAssertEqual(try removed.syncObjects("profiles").first?.localID, kids)
        var draft = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: false)
        let set = try XCTUnwrap(draft.body()["set"] as? SyncJSON)
        XCTAssertEqual(set["delete_ids"] as? [String], [kids])
        draft.entry["profile_deletions"] = [kids: "99"]
        XCTAssertThrowsError(try draft.body())
        let mainRemoval = SyncProfilesDeletion(id: main, name: "Sam", picture: "", revision: 4, destinations: [target])
        XCTAssertThrowsError(try mainRemoval.record(in: &list))
    }

    func testOnlyMarkedPortableSettingsTravelAndPINRequiresFourASCIIDigits() throws {
        let (account, initial, held) = try fixture(active: true)
        var rows = try held.syncObjects("items")
        rows[0]["settings"] = ["quality": 5, "unknown": true, "local": 9]
        rows[0]["changed_here"] = ["quality", "local", "reset"].map { ["field": "settings." + $0, "by": "account"] }
        var changed = held
        changed["items"] = rows
        var draft = try SyncProfiles(account: account, list: initial, held: changed, excluded: ["local"], review: true)
        try draft.fold(accept: false)
        XCTAssertEqual(draft.items[0]["settings"] as? [String: String], ["quality": "5", "local": "1", "reset": ""])
        draft.newPIN[kids] = "١٢٣٤"
        XCTAssertThrowsError(try draft.prepareChoice())
        draft.newPIN[kids] = "0142"
        try draft.prepareChoice()
        XCTAssertEqual(draft.items[1]["pin"] as? [String: String], ["set": "0142"])
        var newer = initial
        newer["version"] = 5
        XCTAssertThrowsError(try draft.commit(to: &newer))
    }

    func testSettingsReadPreservesLiteralTextAndNestedEscapes() throws {
        let bytes = Data(#"{"items":[{"settings":{"a":1.00e-3,"b":[null, {"a":"}\\\""}],"c":null}},{"settings":{"d":"☀"}}]}"#.utf8)
        let rows = try SyncProfilesTexts.decode(bytes).syncObjects("items")
        let first = try XCTUnwrap(rows[0]["_setting_texts"] as? [String: String])
        XCTAssertEqual(first["a"], "1.00e-3")
        XCTAssertEqual(first["b"], #"[null, {"a":"}\\\""}]"#)
        XCTAssertEqual(first["c"], "null")
        XCTAssertEqual((rows[1]["_setting_texts"] as? [String: String])?["d"], #""☀""#)
    }

    func testUncertainDeletionRequiresMatchingVersionAndObservedAbsence() throws {
        let (account, original, held) = try fixture(active: true)
        var list = original
        let target = SyncProfilesDeletion.Destination(id: account.id, label: "Test", server: account.server,
            join: account.join, local: "10", offline: false, removed: false, version: 1, token: "")
        let review = SyncProfilesDeletion(id: kids, name: "Kids", picture: "", revision: 4, destinations: [target])
        try review.record(in: &list)
        var response = held
        response["version"] = 2
        XCTAssertFalse(try SyncProfiles(account: account, list: list, held: response, excluded: [], review: false).alreadyDeleted)
        response["items"] = try Array(held.syncObjects("items").prefix(1))
        XCTAssertTrue(try SyncProfiles(account: account, list: list, held: response, excluded: [], review: false).alreadyDeleted)
        response["version"] = 3
        XCTAssertFalse(try SyncProfiles(account: account, list: list, held: response, excluded: [], review: false).alreadyDeleted)
    }

    func testPickerGroupsOnlySharedMembersAndKeepsLocalNamesDistinct() throws {
        let (account, list, original) = try fixture(active: true)
        var held = original
        held["local_only"] = [["id": "11", "name": "Sam", "has_pin": false, "is_primary": false] as SyncJSON]
        let draft = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: false)
        var second = list
        var server = try XCTUnwrap(list.syncObjects("servers").first)
        server["server_id"] = "second"
        second["servers"] = [server]
        let target = try SyncAccount(server: server, account: list.profileAccount(account))
        var other = try SyncProfiles(account: target, list: second, held: held, excluded: [], review: false)
        other.selection.remove(kids)
        let faces = SyncProfilesFace.grouped([draft, other])
        XCTAssertEqual(faces.count, 4)
        XCTAssertEqual(faces.first { $0.id == main }?.links.count, 2)
        XCTAssertEqual(faces.first { $0.id == kids }?.links.count, 1)
        XCTAssertEqual(Set(faces.filter { $0.shared == nil }.map(\.id)).count, 2)
    }

    func testNameSuffixAndConsentStampSurviveClockSkew() throws {
        let (account, list, held) = try fixture(active: true)
        var draft = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: true)
        let name = String(repeating: "🐱", count: 64)
        draft.items[0]["name"] = name
        draft.items[1]["name"] = name
        draft.items[1]["changed"] = ["name": "2099-01-01T00:00:00.000Z"]
        draft.entry["changed"] = ["uses_profiles": "2099-01-01T00:00:00.000Z"]
        draft.settleNames()
        XCTAssertEqual(draft.items[0].profileName, name)
        XCTAssertEqual(draft.items[1].profileName, String(repeating: "🐱", count: 62) + " 2")
        try draft.prepareChoice()
        let stamps = try XCTUnwrap(draft.entry["changed"] as? [String: String])
        XCTAssertGreaterThan(try XCTUnwrap(stamps["uses_profiles"]), "2099-01-01T00:00:00.000Z")
        XCTAssertNil(stamps["profile_selection"])
    }

    func testRefusedSettingIsSkippedUntilItsValueChanges() throws {
        let (account, list, held) = try fixture(active: true)
        var draft = try SyncProfiles(account: account, list: list, held: held, excluded: ["local"], review: false)
        draft.skippedSettings = try draft.skipped([["sync_id": main, "key": "quality"]])
        func settings(_ draft: SyncProfiles) throws -> SyncJSON {
            let set = try XCTUnwrap(draft.body()["set"] as? SyncJSON)
            return try XCTUnwrap(set.syncObjects("selected").first?["settings"] as? SyncJSON)
        }
        XCTAssertNil(try settings(draft)["quality"])
        draft.items[0]["settings"] = ["quality": "5"]
        XCTAssertEqual(try settings(draft)["quality"] as? Int, 5)
    }

    func testOwnerSettingsRequireExplicitAdoptionAndNeverIncludeLocalKeysOrPIN() throws {
        let (account, list, original) = try fixture(active: true)
        var held = original
        held["overrides"] = [
            ["sync_id": main, "field": "pin", "value": "0000"],
            ["sync_id": main, "field": "settings.local", "value": 6],
            ["sync_id": main, "field": "settings.quality", "value": 7]
        ] as [SyncJSON]
        var draft = try SyncProfiles(account: account, list: list, held: held, excluded: ["local"], review: true)
        XCTAssertEqual(draft.ownerValues(main).count, 1)
        try draft.prepareChoice()
        XCTAssertEqual((draft.items[0]["settings"] as? [String: String])?["quality"], "3")
        draft.adoptOverrides.insert(main + "/settings.quality")
        try draft.prepareChoice()
        XCTAssertEqual((draft.items[0]["settings"] as? [String: String])?["quality"], "7")
    }
}
#endif
