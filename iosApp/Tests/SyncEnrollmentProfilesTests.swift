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
                       heldVersion: Int = 1, token: String = "") throws -> SyncProfiles {
        let entry: SyncJSON = ["account_id": "account", "added_at": "join"]
        let server: SyncJSON = ["server_id": "server", "addresses": [["url": "https://example.org"]], "accounts": [entry]]
        let target = try SyncAccount(server: server, account: entry)
        var set: SyncJSON = ["items": shared, "version": 1]
        set["main"] = shared.first?.sharedID
        let list: SyncJSON = ["version": 1, "servers": [server], "profiles": set, "removed": ["profiles": [SyncJSON]()]]
        let held: SyncJSON = ["items": members, "local_only": locals, "deleted_here": deleted, "max_profiles": maximum,
                              "participating": !members.isEmpty, "edits_token": token, "version": heldVersion]
        return try SyncProfiles(account: target, list: list, held: held, excluded: ["server"], review: review)
    }

    private func pair(from source: [SyncJSON], to target: [SyncJSON], maximum: Int = 0,
                      suggested: Bool = true, remembered: String? = nil) throws -> (SyncJSON, SyncProfileLink) {
        let entry: SyncJSON = ["account_id": "1", "name": "Sam", "added_at": "join"]
        let servers: [SyncJSON] = ["home", "cabin"].map {
            ["server_id": $0, "addresses": [["url": "https://\($0).example.org"]], "accounts": [entry]]
        }
        let list: SyncJSON = ["version": 1, "servers": servers, "removed": ["profiles": [SyncJSON]()],
                              "profiles": ["version": 0, "items": [SyncJSON]()] as SyncJSON]
        func read(_ server: SyncJSON, locals: [SyncJSON], review: Bool) throws -> SyncProfiles {
            let account = try SyncAccount(server: server, account: entry)
            let held: SyncJSON = ["items": [SyncJSON](), "local_only": locals, "deleted_here": [SyncJSON](),
                                  "max_profiles": review ? 0 : maximum, "participating": false, "edits_token": "", "version": 0]
            return try SyncProfiles(account: account, list: list, held: held, excluded: ["server"], review: review)
        }
        let first = try read(servers[0], locals: source, review: true)
        let second = try read(servers[1], locals: target, review: false)
        return (list, try SyncProfileLink(source: first, target: second, participants: [],
                                          suggested: suggested, personalLocalID: remembered))
    }

    func testSuggestionIsScopedToBothMembershipsAndNeverUsesADeclinedAccount() throws {
        let main = local("Main", primary: true)
        let (_, link) = try pair(from: [main], to: [main])
        let first = link.source.account, second = link.target.account
        let match = try XCTUnwrap(SyncProfileSuggestion.match(in: [first, second], excluding: []))
        XCTAssertNil(SyncProfileSuggestion.match(in: [second, first], excluding: [match.id]))
        var row = link.target.entry
        row["added_at"] = "later"
        let server: SyncJSON = ["server_id": second.server, "addresses": [SyncJSON]()]
        let replacement = try SyncAccount(server: server, account: row)
        XCTAssertNotNil(SyncProfileSuggestion.match(in: [first, replacement], excluding: [match.id]))
        row["uses_profiles"] = false
        XCTAssertNil(try SyncProfileSuggestion.match(in: [first, SyncAccount(server: server, account: row)], excluding: []))
    }

    func testManualReviewNeedsIdentityAndSelectsOnlyRememberedAdultExtras() throws {
        let primary = local("Sam", primary: true)
        let source = [primary, local("Travel"), local("Family"), local("Child", child: true), local("Private", pin: true)]
        var (list, link) = try pair(from: source, to: [local("Other", primary: true)], suggested: false, remembered: "Travel")
        XCTAssertFalse(link.confirmed)
        XCTAssertEqual(link.included, ["Travel"])
        XCTAssertEqual(link.extras.map(\.name), ["Travel", "Family"])
        XCTAssertThrowsError(try link.commit(to: &list, verifiedPIN: nil))
        XCTAssertNil(try list.profileAccount(link.target.account)["uses_profiles"])
        link.confirmed = true
        try link.commit(to: &list, verifiedPIN: nil)
        let items = list.mergeMap("profiles").mergeRows("items")
        XCTAssertEqual(items.map(\.profileName), ["Sam", "Travel"])
        XCTAssertEqual(items.last?["settings"] as? [String: String], ["quality": "3"])
        for account in [link.source.account, link.target.account] {
            let entry = try list.profileAccount(account)
            XCTAssertEqual(entry["uses_profiles"] as? Bool, true)
            XCTAssertEqual(entry.mergeStrings("profile_selection"), items.map(\.sharedID))
        }
        XCTAssertEqual(try list.profileAccount(link.target.account)["profile_matches"] as? [String: String],
                       [link.source.main: "Other"])
    }

    func testBothPINsRequireAChoiceAndCorrectlyFormedVerificationBeforeEitherMembershipChanges() throws {
        let main = local("Main", primary: true, pin: true)
        var (list, link) = try pair(from: [main], to: [main])
        let original = try list.syncData
        XCTAssertTrue(link.confirmed)
        XCTAssertNil(link.pinSource)
        XCTAssertThrowsError(try link.commit(to: &list, verifiedPIN: "1234"))
        link.pinSource = link.target.account.id
        XCTAssertThrowsError(try link.commit(to: &list, verifiedPIN: nil))
        XCTAssertThrowsError(try link.commit(to: &list, verifiedPIN: "012"))
        XCTAssertEqual(try list.syncData, original)
        try link.commit(to: &list, verifiedPIN: "0142")
        let item = try XCTUnwrap(list.mergeMap("profiles").mergeRows("items").first)
        XCTAssertEqual(item.mergeMap("pin")["set"] as? String, "0142")
        XCTAssertFalse(item.requiresPINRecovery)
    }

    func testOnlyProtectedSideRemainsProtectedAndReviewInvalidatesOnAccountChange() throws {
        let main = local("Main", primary: true)
        let protected = local("Private", primary: true, pin: true)
        for first in [true, false] {
            var (list, link) = try pair(from: [first ? protected : main], to: [first ? main : protected])
            XCTAssertEqual(link.pinSource, first ? link.source.account.id : link.target.account.id)
            XCTAssertThrowsError(try link.commit(to: &list, verifiedPIN: nil))
            var changed = link.target.entry
            changed["uses_profiles"] = false
            try list.replaceProfileAccount(link.target.account, changed)
            XCTAssertThrowsError(try link.commit(to: &list, verifiedPIN: "0123"))
            link.pinSource = nil
            XCTAssertThrowsError(try link.commit(to: &list, verifiedPIN: "0123"))
        }
    }

    func testReviewNeverPairsByNameOrImportsAChildAndRespectsCapacity() throws {
        let main = local("Main", primary: true)
        var child = shared("Kids")
        child["is_child"] = true
        var review = try draft([main, local("Other")], shared: [shared("Main"), child, shared("Other"), shared("Travel")], maximum: 3)
        review.preparePersonalReview()
        XCTAssertEqual(review.matches, [review.main: "Main"])
        XCTAssertFalse(review.followAll)
        XCTAssertEqual(review.selection, [review.main, "shared-Travel"])
        XCTAssertTrue(review.bringing.isEmpty)
        XCTAssertNil(review.entry["uses_profiles"])
        var (list, link) = try pair(from: [main, local("Other"), local("Travel")], to: [main, local("OTHER")],
                                    maximum: 2, remembered: "Travel")
        XCTAssertTrue(link.included.isEmpty)
        XCTAssertEqual(link.extras.map(\.name), ["Travel"])
        link.included.insert("Travel")
        XCTAssertFalse(link.fits)
        XCTAssertThrowsError(try link.commit(to: &list, verifiedPIN: nil))
        link.included.removeAll()
        try link.commit(to: &list, verifiedPIN: nil)
        XCTAssertEqual(list.mergeMap("profiles").mergeRows("items").map(\.profileName), ["Main"])
        XCTAssertThrowsError(try pair(from: [main], to: [local("Child", primary: true, child: true)]))
    }

    func testExplicitUndoKeepsTheSharedPictureAndCannotBeAuthorizedByAnOldToken() throws {
        var member = local("Main", primary: true)
        member["sync_id"] = "shared-Main"
        member["picture"] = "preset:farm-cat"
        member["changed_here"] = [["by": "account", "field": "picture"]]
        var review = try draft([], shared: [shared("Main")], members: [member], token: "current")
        XCTAssertTrue(review.needsEditDecision)
        XCTAssertFalse(review.canDeliver(approved: nil))
        XCTAssertFalse(review.canDeliver(approved: "old"))
        XCTAssertTrue(review.canDeliver(approved: "current"))
        try review.fold(accept: false)
        XCTAssertEqual(review.items[0].mergeText("picture"), "")
        try review.fold(accept: true)
        XCTAssertEqual(review.items[0].mergeText("picture"), "preset:farm-cat")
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
        XCTAssertFalse(SyncProfilesAPI.matches(account, target: target, expectedLogin: nil))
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

    func testRelinkingNeverDropsARestrictionFromANewerParticipatingAccount() throws {
        var restrictedShared = shared("Main")
        restrictedShared["max_content_rating"] = "PG"
        var unrestrictedMember = local("Main", primary: true)
        unrestrictedMember["sync_id"] = "shared-Main"
        let recovered = try draft([], shared: [restrictedShared], members: [unrestrictedMember], heldVersion: 2)
        let (_, sample) = try pair(from: [local("Sam", primary: true)], to: [local("Other", primary: true)])
        XCTAssertThrowsError(try SyncProfileLink(source: recovered, target: sample.target,
                                                participants: [], suggested: true))
    }
}
#endif
