#if !os(tvOS)
import XCTest
@testable import Silo

final class SyncEnrollmentProfilesTests: XCTestCase {
    private func local(_ name: String, primary: Bool = false, pin: Bool = false, child: Bool = false) -> SyncJSON {
        ["id": name, "name": name, "is_primary": primary, "has_pin": pin, "picture": "", "is_child": child,
         "settings": ["quality": 3, "server": 2], "max_content_rating": "", "max_advisory_age": NSNull(),
         "requests_blocked": child, "require_advisory_age": false]
    }

    private func shared(_ name: String) -> SyncJSON {
        var item = local(name)
        item["sync_id"] = "shared-" + name
        item["settings"] = [String: String]()
        item["pin"] = ["clear": true]
        return item
    }

    private func draft(_ locals: [SyncJSON], shared: [SyncJSON] = [], members: [SyncJSON] = [],
                       maximum: Int = 0, deleted: [SyncJSON] = [], review: Bool = true,
                       heldVersion: Int = 1) throws -> SyncProfiles {
        let entry: SyncJSON = ["account_id": "account", "added_at": "join"]
        let server: SyncJSON = ["server_id": "server", "addresses": [["url": "https://example.org"]], "accounts": [entry]]
        let target = try SyncAccount(server: server, account: entry)
        var set: SyncJSON = ["items": shared, "version": 1]
        set["main"] = shared.first?.sharedID
        let list: SyncJSON = ["version": 1, "servers": [server], "profiles": set, "removed": ["profiles": [SyncJSON]()]]
        let held: SyncJSON = ["items": members, "local_only": locals, "deleted_here": deleted, "max_profiles": maximum,
                              "participating": !members.isEmpty, "edits_token": "", "version": heldVersion]
        return try SyncProfiles(account: target, list: list, held: held, excluded: ["server"], review: review)
    }

    func testDefaultSeedsPrimaryAndBringsChildOnceEvenWhenServerIsFull() throws {
        let locals = [local("Parent", primary: true), local("Child", child: true)]
        for review in [false, true] {
            let input = try draft(locals, maximum: 2, review: review)
            guard case .ready(var choice) = SyncEnrollmentProfiles.prepareDefault(from: input) else { return XCTFail() }
            XCTAssertEqual(input.items.count, review ? 1 : 0)
            XCTAssertTrue(input.bringing.isEmpty)
            XCTAssertEqual(choice.items.count, 1)
            XCTAssertEqual(choice.matches[choice.main], "Parent")
            XCTAssertEqual(choice.bringing, ["Child"])
            XCTAssertNil(choice.entry["uses_profiles"])
            try choice.fold(accept: false)
            try choice.prepareChoice()
            let selected = try choice.body().mergeMap("set").syncObjects("selected")
            XCTAssertEqual(selected.map(\.profileName), ["Parent", "Child"])
            XCTAssertEqual(selected.last?["is_child"] as? Bool, true)
            XCTAssertEqual(selected.last?["requests_blocked"] as? Bool, true)
            XCTAssertEqual(selected.last?["settings"] as? [String: Int], ["quality": 3])
        }
    }

    func testMatchesConsumeNoNewPlacesAndOverCapacityOrCaseCollisionRequireReview() throws {
        let main = local("Parent", primary: true)
        let items = [shared("Parent"), shared("Other")]
        let full = try draft([main, local("Other")], shared: items, maximum: 2)
        guard case .ready(let choice) = SyncEnrollmentProfiles.prepareDefault(from: full) else { return XCTFail() }
        XCTAssertTrue(choice.bringing.isEmpty)
        XCTAssertEqual(choice.matches["shared-Other"], "Other")
        let capacity = try draft([main], shared: items, maximum: 1)
        guard case .review(_, .capacity) = SyncEnrollmentProfiles.prepareDefault(from: capacity) else { return XCTFail() }
        let conflict = try draft([main, local("OTHER")], shared: items)
        guard case .review(_, .nameCollision) = SyncEnrollmentProfiles.prepareDefault(from: conflict) else { return XCTFail() }
    }

    func testSensitiveEditsDeletionsAndRestrictionDifferencesRequireReview() throws {
        var member = local("Main", primary: true)
        member["sync_id"] = "shared-Main"
        member["changed_here"] = [["by": "account", "field": "is_child"]]
        let sensitive = try draft([], shared: [shared("Main")], members: [member])
        guard case .review(_, .sensitive) = SyncEnrollmentProfiles.prepareDefault(from: sensitive) else { return XCTFail() }
        let deleted = try draft([local("Main", primary: true)], deleted: [["by": "account", "sync_id": "lost"]])
        guard case .review(_, .deletion) = SyncEnrollmentProfiles.prepareDefault(from: deleted) else { return XCTFail() }
        for field in ["is_child", "requests_blocked", "require_advisory_age", "max_advisory_age", "max_content_rating"] {
            var main = local("Main", primary: true)
            main[field] = field == "max_content_rating" ? "PG" as Any : (field == "max_advisory_age" ? 10 as Any : true)
            let input = try draft([main], shared: [shared("Main")])
            guard case .review(_, .restrictions) = SyncEnrollmentProfiles.prepareDefault(from: input) else {
                return XCTFail(field)
            }
        }
    }

    func testRecoveryRequiresVerifiedPINAndProtectedLocalClearsAreNeverAssumed() throws {
        let main = local("Main", primary: true, pin: true)
        var input = try draft([main])
        guard case .review(_, .pin) = SyncEnrollmentProfiles.prepareDefault(from: input) else { return XCTFail() }
        input.newPIN[input.main] = "1234"
        guard case .review(_, .pin) = SyncEnrollmentProfiles.prepareDefault(from: input) else { return XCTFail() }
        try input.recordVerifiedPIN("1234", for: input.main)
        guard case .ready = SyncEnrollmentProfiles.prepareDefault(from: input) else { return XCTFail() }
        let clear = try draft([main], shared: [shared("Main")])
        guard case .review(_, .pin) = SyncEnrollmentProfiles.prepareDefault(from: clear) else { return XCTFail() }
        var old = local("Old")
        old["max_advisory_age"] = nil
        let unsupported = try draft([local("Main", primary: true), old])
        guard case .unsupported = SyncEnrollmentProfiles.prepareDefault(from: unsupported) else { return XCTFail() }
    }

    func testPersonalLoginBindingRejectsPairedReplacedAndOtherLocalSessions() throws {
        let target = try draft([local("Main", primary: true)]).account
        var account = Account(serverId: "server", origin: target.address, serverUserId: target.account,
                              accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        let selection = SyncLoginSelection(account)
        XCTAssertTrue(SyncProfilesAPI.matches(account, target: target, expectedLogin: selection))
        let other = Account(serverId: account.serverId, origin: account.origin, serverUserId: account.serverUserId,
                            accessToken: "synthetic", refreshToken: nil, epoch: account.epoch)
        XCTAssertFalse(SyncProfilesAPI.matches(other, target: target, expectedLogin: selection))
        account.tvOwner = .init(pairing: "tv", server: "server", account: "account", join: "join")
        XCTAssertFalse(SyncProfilesAPI.matches(account, target: target, expectedLogin: selection))
        account.tvOwner = nil
        account.epoch = UUID()
        XCTAssertFalse(SyncProfilesAPI.matches(account, target: target, expectedLogin: selection))
    }

    @MainActor func testDeliveryExcludesOfflineSecondaryAndDoesNotFollowReplacement() throws {
        let target = try draft([local("Main", primary: true)]).account
        let row: SyncJSON = ["account_id": target.account, "added_at": target.join, "uses_profiles": true]
        let current = try SyncAccount(server: ["server_id": target.server, "addresses": [["url": target.address]]], account: row)
        let offline = try SyncAccount(server: ["server_id": "other", "addresses": [SyncJSON]()], account: row)
        XCTAssertEqual(try SyncStore.profileDestinations(in: [offline, current], only: target).map(\.id), [target.id])
        XCTAssertEqual(try SyncStore.profileDestinations(in: [offline, current], only: nil).count, 2)
        let replaced = try SyncAccount(server: ["server_id": target.server, "addresses": [SyncJSON]()],
                                       account: ["account_id": target.account, "added_at": "new", "uses_profiles": true])
        XCTAssertThrowsError(try SyncStore.profileDestinations(in: [offline, replaced], only: target))
    }

    func testRecoveredParticipatingRestrictionDropRequiresReview() throws {
        var restrictedShared = shared("Main")
        restrictedShared["max_content_rating"] = "PG"
        var unrestrictedMember = local("Main", primary: true)
        unrestrictedMember["sync_id"] = "shared-Main"
        unrestrictedMember["max_content_rating"] = ""
        let input = try draft([], shared: [restrictedShared], members: [unrestrictedMember], heldVersion: 2)
        guard case .review(_, .restrictions) = SyncEnrollmentProfiles.prepareDefault(from: input) else {
            return XCTFail("Expected review when a newer participating account drops an existing shared restriction")
        }
    }
}
#endif
