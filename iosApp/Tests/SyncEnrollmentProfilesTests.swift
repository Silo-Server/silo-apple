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
                       heldVersion: Int = 1, token: String = "", participating: Bool = false) throws -> SyncProfiles {
        var entry: SyncJSON = ["account_id": "account", "added_at": "join"]
        if participating { entry["uses_profiles"] = true }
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
                      separate: Bool = false) throws -> (SyncJSON, SyncProfileLink) {
        var entry: SyncJSON = ["account_id": "1", "name": "Sam", "added_at": "join"]
        if separate { entry["uses_profiles"] = false }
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
        return (list, try SyncProfileLink(source: first, target: second, participants: []))
    }

    func testSourceChoicesRespectSavedSetAndEligibilityRegardlessOfUsername() throws {
        let main = local("Main", primary: true)
        var (list, link) = try pair(from: [main], to: [main], separate: true)
        let target = link.target.account
        let other = link.source.account
        func account(_ id: String, sharing: Bool) throws -> SyncAccount {
            try SyncAccount(server: ["server_id": id, "addresses": [SyncJSON]()],
                            account: ["account_id": "2", "name": "Alex", "uses_profiles": sharing])
        }
        let different = try account("work", sharing: false)
        let shared = try account("travel", sharing: true)
        let offline = try account("offline", sharing: true)
        func choices(_ others: [SyncAccount], saved: Bool = false) -> SyncProfileChoices {
            SyncProfileChoices(target: target, accounts: [target] + others, hasSavedProfiles: saved) { $0.id != offline.id }
        }
        XCTAssertTrue(choices([]).sources.isEmpty)
        XCTAssertEqual(choices([other, different]).sources.map(\.id), [other.id, different.id])
        XCTAssertTrue(choices([other], saved: true).sources.isEmpty)
        XCTAssertTrue(choices([other, offline], saved: true).sources.isEmpty)
        let existing = choices([other, offline, shared], saved: true)
        XCTAssertEqual(existing.sources.map(\.id), [shared.id])
        XCTAssertEqual(existing.participants.map(\.id), [offline.id, shared.id])
        link.confirmed = true
        try link.commit(to: &list, verifiedPIN: nil)
        for member in [target, other] {
            XCTAssertEqual(try list.profileAccount(member)["uses_profiles"] as? Bool, true)
        }
    }

    @MainActor func testStartingProfileChoicesRequireTwoEligibleAccountsAndNoSavedGroup() throws {
        var vault = try SyncVault.fresh()
        var list = try vault.list
        let ids = ["home", "cabin", "studio", "guest"]
        let accounts = ids.map {
            Account(serverId: $0, origin: "https://\($0).example.org", serverUserId: "1",
                    accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        }
        list["servers"] = accounts.map { login -> SyncJSON in
            ["server_id": login.serverId, "sign_in": "password", "addresses": [["url": login.origin]],
             "accounts": [["account_id": "1", "name": "admin", "added_at": "join"]]]
        }
        vault.listBytes = try list.syncData
        let store = SyncStore(vault: vault, persist: { _ in })
        func choices(_ count: Int) -> [String] {
            let overview = SyncOverview(store: store, saved: Array(accounts.prefix(count)), verifiedServer: { $0.serverId })
            return store.firstProfileSources(overview: overview).map(\.server)
        }
        XCTAssertTrue(choices(1).isEmpty)
        XCTAssertEqual(choices(2), ["home", "cabin"])
        XCTAssertEqual(choices(4), ids)
        let first = try XCTUnwrap(store.accounts.first)
        var entry = try list.profileAccount(first)
        entry["uses_profiles"] = true
        try list.replaceProfileAccount(first, entry)
        vault.listBytes = try list.syncData
        try store.save(vault)
        XCTAssertTrue(choices(4).isEmpty)
        entry["uses_profiles"] = false
        try list.replaceProfileAccount(first, entry)
        list["profiles"] = ["items": [shared("Jamie")], "main": "shared-Jamie", "version": 1] as SyncJSON
        vault.listBytes = try list.syncData
        try store.save(vault)
        XCTAssertTrue(choices(4).isEmpty)
    }

    @MainActor func testOnlyUsableAccountsCanShareAndQueuedDetachNeedsAttention() throws {
        var vault = try SyncVault.fresh()
        var list = try vault.list
        let name = UUID().uuidString
        let rows: [SyncJSON] = ["home", "cabin"].map {
            ["server_id": $0, "name": "Cinema", "sign_in": "password",
             "addresses": [["url": "https://\($0).example.org"]], "accounts": [["account_id": name, "added_at": "join"]]]
        }
        list["servers"] = rows
        vault.listBytes = try list.syncData
        let store = SyncStore(vault: vault, persist: { _ in })
        let home = try XCTUnwrap(store.accounts.first)
        let cabin = try XCTUnwrap(store.accounts.last)
        XCTAssertNotEqual(store.profileLabel(home), store.profileLabel(cabin))
        let login = Account(serverId: cabin.server, origin: cabin.address, serverUserId: name,
                            accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        func overview() -> SyncOverview {
            SyncOverview(store: store, saved: [login], verifiedServer: { $0.serverId })
        }
        XCTAssertFalse(overview().canShare(home, store: store))
        XCTAssertTrue(overview().canShare(cabin, store: store))
        SyncProfileAttention.shared.set(cabin, pending: true)
        defer { SyncProfileAttention.shared.set(cabin, pending: false) }
        XCTAssertFalse(store.profileNeedsAttention(cabin))
        XCTAssertEqual(store.profileChoices(for: home, overview: overview()).sources.map(\.id), [cabin.id])
        var entry = try list.profileAccount(cabin)
        entry["profile_detach"] = true
        try list.replaceProfileAccount(cabin, entry)
        vault.listBytes = try list.syncData
        try store.save(vault)
        XCTAssertTrue(store.profileChoices(for: home, overview: overview()).sources.isEmpty)
        XCTAssertTrue(overview().actions.contains { $0.route == .page(.profiles) })
    }

    func testSharedExtrasRequireOptInAndDeliveryIncludesTheWholeGroupOnce() throws {
        let main = shared("Jamie")
        let extra = shared("Travel")
        var current = local("Jamie", primary: true)
        current["sync_id"] = main.sharedID
        var guest = local("Travel")
        guest["sync_id"] = extra.sharedID
        let rows: [SyncJSON] = ["home", "cabin", "city"].map { id in
            ["server_id": id, "addresses": [["url": "https://\(id).example.org"]],
             "accounts": [["account_id": "1", "added_at": "join", "uses_profiles": id != "cabin"] as SyncJSON]]
        }
        let accounts = try rows.map { try SyncAccount(server: $0, account: XCTUnwrap($0.mergeRows("accounts").first)) }
        var list: SyncJSON = ["version": 7, "servers": rows, "removed": ["profiles": [SyncJSON]()],
                              "profiles": ["version": 1, "items": [main, extra], "main": main.sharedID] as SyncJSON]
        var source = try SyncProfiles(account: accounts[0], list: list,
            held: ["items": [current, guest], "local_only": [SyncJSON](), "deleted_here": [SyncJSON](),
                   "max_profiles": 0, "participating": true, "edits_token": "", "version": 1],
            excluded: [], review: true)
        let target = try SyncProfiles(account: accounts[1], list: list,
            held: ["items": [SyncJSON](), "local_only": [local("Jay", primary: true)], "deleted_here": [SyncJSON](),
                   "max_profiles": 0, "participating": false, "edits_token": "", "version": 0],
            excluded: [], review: false)
        var link = try SyncProfileLink(source: source, target: target, participants: [accounts[2], accounts[0]])
        XCTAssertEqual(link.destinations.map(\.id), accounts.map(\.id))
        XCTAssertEqual(link.extras.map(\.name), ["Travel"])
        XCTAssertTrue(link.included.isEmpty)
        link.confirmed = true
        try link.commit(to: &list, verifiedPIN: nil)
        XCTAssertEqual(try list.profileAccount(accounts[1]).mergeStrings("profile_selection"), [main.sharedID])
        XCTAssertEqual(list.mergeMap("profiles").mergeRows("items").map(\.sharedID), [main.sharedID, extra.sharedID])

        // A server behind the saved PIN change cannot supply its proof.
        source.items[0].setSharedPIN(["set": "1234"])
        XCTAssertThrowsError(try SyncProfileLink(source: source, target: target, participants: [])) {
            XCTAssertEqual($0 as? SyncFailure, .changed)
        }
    }

    func testManualReviewRequiresExplicitIdentityAndExtraProfileChoices() throws {
        let primary = local("Sam", primary: true)
        let source = [primary, local("Travel"), local("Family"), local("Child", child: true), local("Private", pin: true)]
        var (list, link) = try pair(from: source, to: [local("Other", primary: true)])
        XCTAssertFalse(link.confirmed)
        XCTAssertTrue(link.included.isEmpty)
        XCTAssertEqual(link.extras.map(\.name), ["Travel", "Family"])
        XCTAssertThrowsError(try link.commit(to: &list, verifiedPIN: nil))
        XCTAssertNil(try list.profileAccount(link.target.account)["uses_profiles"])
        link.confirmed = true
        link.included.insert("Travel")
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
        XCTAssertFalse(link.confirmed)
        link.confirmed = true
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
            link.confirmed = true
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
        XCTAssertEqual(review.selection, [review.main])
        XCTAssertTrue(review.bringing.isEmpty)
        XCTAssertNil(review.entry["uses_profiles"])
        var (list, link) = try pair(from: [main, local("Other"), local("Travel")], to: [main, local("OTHER")],
                                    maximum: 2)
        link.confirmed = true
        XCTAssertTrue(link.included.isEmpty)
        XCTAssertEqual(link.extras.map(\.name), ["Travel"])
        link.included.insert("Travel")
        XCTAssertFalse(link.fits)
        XCTAssertThrowsError(try link.commit(to: &list, verifiedPIN: nil))
        link.included.removeAll()
        try link.commit(to: &list, verifiedPIN: nil)
        XCTAssertEqual(list.mergeMap("profiles").mergeRows("items").map(\.profileName), ["Main"])
        XCTAssertThrowsError(try pair(from: [main], to: [local("Child", primary: true, child: true)])) {
            XCTAssertEqual($0 as? SyncProfileLinkIssue, .adultOnly)
        }
        XCTAssertThrowsError(try pair(from: [main], to: [local("User", primary: true), local("MAIN")])) {
            XCTAssertEqual($0 as? SyncProfileLinkIssue, .duplicateName)
        }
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
        let (_, sample) = try pair(from: [local("Sam", primary: true)], to: [local("Other", primary: true)])
        func link(_ saved: SyncJSON) throws -> SyncProfileLink {
            let recovered = try draft([], shared: [saved], members: [unrestrictedMember],
                                      heldVersion: 2, participating: true)
            return try SyncProfileLink(source: recovered, target: sample.target, participants: [])
        }
        XCTAssertNoThrow(try link(shared("Main")))
        XCTAssertThrowsError(try link(restrictedShared)) { XCTAssertEqual($0 as? SyncFailure, .changed) }
    }
}
#endif
