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

    @MainActor func testDeletionReviewUsesCachedSecondaryWhenRoutesAreExhausted() async throws {
        let (account, initial, held) = try fixture(active: true)
        var list = initial
        var secondary = try list.profileAccount(account)
        secondary["profile_matches"] = [kids: "27"]
        let server: SyncJSON = ["server_id": "backup", "accounts": [secondary], "addresses": [SyncJSON]()]
        list["servers"] = try list.syncObjects("servers") + [server]
        let backup = try SyncAccount(server: server, account: secondary)
        let draft = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: false)
        let fresh = try await SyncProfilesDeletion.destination(for: kids, target: account, entry: list.profileAccount(account)) {
            draft
        }
        let origin = try XCTUnwrap(fresh)
        XCTAssertFalse(origin.offline)
        XCTAssertEqual(origin.local, "10")
        XCTAssertEqual(origin.version, draft.base)
        XCTAssertEqual(origin.token, draft.edits)

        let cached = try await SyncProfilesDeletion.destination(for: kids, target: backup, entry: secondary) {
            // An empty candidate list follows the same exhaustion path as the last failed URL.
            _ = try await backup.connect(key: false)
            XCTFail("Unexpected route for the secondary account")
            return draft
        }
        let offline = try XCTUnwrap(cached)
        XCTAssertTrue(offline.offline)
        XCTAssertEqual(offline.local, "27")
        XCTAssertNil(offline.version)
        XCTAssertNil(offline.token)
        let review = SyncProfilesDeletion(id: kids, name: "Kids", picture: "", revision: 4, destinations: [origin, offline])
        try review.record(in: &list)
        let pending = try list.profileAccount(backup)["profile_deletions"] as? [String: String]
        XCTAssertEqual(pending?[kids], "27")
    }

    @MainActor func testDeletionReviewBlocksUncertainDestinationsAndHardFailures() async throws {
        let (account, list, held) = try fixture(active: true)
        let entry = try list.profileAccount(account)
        var cached = entry
        cached["profile_matches"] = [kids: "99"]
        do {
            _ = try await SyncProfilesDeletion.destination(for: kids, target: account, entry: entry) {
                throw SyncFailure.unavailable
            }
            XCTFail("An offline account requires a cached match")
        } catch SyncFailure.changed {}
        do {
            _ = try await SyncProfilesDeletion.destination(for: kids, target: account, entry: cached) {
                try SyncProfiles(account: account, list: list, held: held, excluded: [], review: false)
            }
            XCTFail("A fresh local ID must agree with the cached match")
        } catch SyncFailure.changed {}
        for failure in [SyncFailure.serverKeyChanged, .renewSignIn, .unsupported, .malformed, .changed, .server(403)] {
            do {
                _ = try await SyncProfilesDeletion.destination(for: kids, target: account, entry: cached) { throw failure }
                XCTFail("A cached match cannot override a failed server check")
            } catch let error as SyncFailure { XCTAssertEqual(error, failure) }
        }
        do {
            _ = try await SyncProfilesDeletion.destination(for: kids, target: account, entry: cached) {
                throw URLError(.cancelled)
            }
            XCTFail("Cancellation cannot authorize an offline review")
        } catch let error as URLError { XCTAssertEqual(error.code, .cancelled) }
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

    func testSharedPINChecksOnlyShownParticipatingSessions() throws {
        let (account, list, held) = try fixture(active: true)
        var first = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: false)
        first.loginEpoch = UUID()
        var server = try XCTUnwrap(list.syncObjects("servers").first)
        server["server_id"] = "secondary"
        var other = list
        other["servers"] = [server]
        let target = try SyncAccount(server: server, account: list.profileAccount(account))
        var second = try SyncProfiles(account: target, list: other, held: held, excluded: [], review: false)
        second.loginEpoch = UUID()
        let face = try XCTUnwrap(SyncProfilesFace.grouped([first, second]).first { $0.shared == main })
        let chosen = try XCTUnwrap(face.links.first)
        let recipients = face.additionalRecipients(after: chosen)
        XCTAssertEqual(recipients.map(\.id), [target.id])
        let shown = try XCTUnwrap(recipients.first)
        XCTAssertTrue(face.stillParticipates(shown, in: second))
        XCTAssertFalse(face.stillParticipates(shown, in: first))
        second.selection.remove(main)
        XCTAssertFalse(face.stillParticipates(shown, in: second))
        second.selection.insert(main)
        second.entry["profile_detach"] = true
        XCTAssertFalse(face.stillParticipates(shown, in: second))
        second.entry["profile_detach"] = false
        second.loginEpoch = UUID()
        XCTAssertFalse(face.stillParticipates(shown, in: second))
        let unprotected = try XCTUnwrap(SyncProfilesFace.grouped([first, second]).first { $0.shared == kids })
        XCTAssertTrue(unprotected.additionalRecipients(after: try XCTUnwrap(unprotected.links.first)).isEmpty)
    }

    func testCaseVariantsKeepOldestSpellingAndReserveExistingSuffixes() throws {
        let (account, list, held) = try fixture(active: true)
        var draft = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: true)
        draft.items[0]["name"] = "Sam"
        draft.items[1]["name"] = "sam"
        draft.items[1]["changed"] = ["name": "2026-01-02T00:00:00.000Z"]
        draft.items.append(["sync_id": "third", "name": "SAM 2"])
        draft.settleNames()
        XCTAssertEqual(draft.items.map(\.profileName), ["Sam", "sam 3", "SAM 2"])
        draft.settleNames()
        XCTAssertEqual(draft.items.map(\.profileName), ["Sam", "sam 3", "SAM 2"])
        draft.items.removeLast()
        try draft.prepareChoice()
        XCTAssertEqual(try draft.body().mergeMap("set").mergeRows("selected").map(\.profileName), ["Sam", "sam 3"])
    }

    func testRolesUseTheSameExactWireValuesAsTheAccountEndpoint() throws {
        for raw in ["user", "admin", "USER", " user ", "unknown"] {
            let row: SyncJSON = ["role": raw]
            let value = try HTTPClient.makeJSONDecoder().decode(APIv2AccountRole.self, from: JSONEncoder().encode(raw))
            XCTAssertEqual(row.syncAccountRole, value)
            XCTAssertEqual(row.syncAccountRole == .user, raw == "user")
        }
        XCTAssertNil(SyncJSON().syncAccountRole)
    }

    func testAvatarUsesOnlyEffectiveServerOriginForPinnedTrust() throws {
        let (account, _, _) = try fixture()
        let route = try SyncTransport(serverAddress: "http://nas.example/media", pin: Data(count: 32), upgrade: true)
        let api = SyncProfilesAPI(target: account, transport: route, headers: ["Authorization": "Bearer synthetic"], signed: true)
        let relative = try api.avatarURL(["avatar_url": "/avatars/kids.webp"])
        XCTAssertEqual(relative.absoluteString, "https://nas.example:80/media/avatars/kids.webp")
        let session = route.avatarSession(for: relative)
        XCTAssertTrue(session.delegate is SyncServerTrust)
        XCTAssertTrue(session === route.avatarSession(for: try XCTUnwrap(URL(string: "https://NAS.example:80/picture"))))
        for address in ["https://nas.example/picture", "https://nas.example.cdn.test:80/picture", "https://cdn.test/image?key=x"] {
            let url = try api.avatarURL(["avatar_url": address])
            XCTAssertTrue(route.avatarSession(for: url) === SyncTransport.session)
        }
        XCTAssertThrowsError(try api.avatarURL(["avatar_url": "https://user:pass@nas.example:80/image"]))
        XCTAssertThrowsError(try api.avatarURL(["avatar_url": "http://cdn.test/image"]))
    }

    func testAvatarChecksDeclaredAndStreamedSizeWithoutSendingAccountCredentials() async throws {
        let stub = StubURLProtocol.Handler()
        let url = try XCTUnwrap(URL(string: "https://cdn.example/image"))
        stub.expect(StubURLProtocol.any) { _ in
            .init(status: 200, headers: ["Content-Type": "image/png"], body: Data(count: 4))
        }
        stub.expect(StubURLProtocol.any) { _ in
            .init(status: 200, headers: ["Content-Type": "image/png", "Content-Length": "500"], body: Data(count: 1))
        }
        stub.expect(StubURLProtocol.any) { _ in
            .init(status: 200, headers: ["Content-Type": "image/png"], body: Data(count: 5))
        }
        let session = stub.makeSession()
        defer { session.invalidateAndCancel() }
        let exact = try await SyncProfilesAPI.downloadPicture(url, using: session, limit: 4)
        XCTAssertEqual(exact.count, 4)
        for _ in 0..<2 {
            do {
                _ = try await SyncProfilesAPI.downloadPicture(url, using: session, limit: 4)
                XCTFail("An oversized avatar must be refused")
            } catch SyncFailure.tooLarge {}
        }
        XCTAssertEqual(stub.requests.count, 3)
        XCTAssertTrue(stub.requests.allSatisfy {
            $0.header("Authorization") == nil && $0.header("X-Profile-Token") == nil && $0.header("Cookie") == nil
        })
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

    private func recovered(_ id: String, local: String, name: String, protected: Bool = false) -> SyncJSON {
        ["sync_id": id, "id": local, "name": name, "is_primary": id == main, "has_pin": protected,
         "picture": "", "requests_blocked": true, "is_child": id != main, "max_content_rating": "PG",
         "max_advisory_age": 9, "require_advisory_age": true, "settings": ["quality": 3]]
    }

    func testRebuiltPINRequiresProofBeforeUnprotectedJoinEvenForLegacyKeep() throws {
        let (account, initial, _) = try fixture()
        var list = initial
        list["profiles"] = ["version": 0, "items": [SyncJSON]()] as SyncJSON
        let origin = recovered(main, local: "9", name: "Sam", protected: true)
        var held: SyncJSON = ["version": 3, "participating": true, "max_profiles": 4, "edits_token": "",
                              "items": [origin], "local_only": [SyncJSON](), "deleted_here": [SyncJSON]()]
        var review = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: true)
        try review.prepareChoice()
        XCTAssertEqual(review.items.first?["pin_recovery_required"] as? Bool, true)
        XCTAssertEqual(review.items.first?.stamp("pin"), review.items.first?.stamp("pin_recovery_required"))
        try review.commit(to: &list)
        held["participating"] = false
        held["items"] = [SyncJSON]()
        held["local_only"] = [["id": "12", "is_primary": true, "name": "Local", "has_pin": false] as SyncJSON]
        var join = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: true)
        XCTAssertThrowsError(try join.prepareChoice())
        XCTAssertThrowsError(try join.recordVerifiedPIN("1234", for: main))
        join.newPIN[main] = "1234"
        XCTAssertThrowsError(try join.prepareChoice())
        join.newPIN = [:]
        join.items[0]["pin_recovery_required"] = nil
        XCTAssertThrowsError(try join.body())
        join.clearPIN.insert(main)
        XCTAssertThrowsError(try join.prepareChoice())

        try review.recordVerifiedPIN("0142", for: main)
        try review.prepareChoice()
        XCTAssertEqual(review.items[0]["pin_recovery_required"] as? Bool, false)
        try review.commit(to: &list)
        var allowed = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: true)
        try allowed.prepareChoice()
        let row = try XCTUnwrap(allowed.body().mergeMap("set").mergeRows("selected").first)
        XCTAssertEqual(row.mergeMap("pin")["set"] as? String, "0142")
        XCTAssertNil(row["pin_recovery_required"])
        XCTAssertNil(row["recovered_version"])
    }

    func testRecoveryPrefersNewerSourceRegardlessOfListVersionAndImportOrder() throws {
        let (account, initial, _) = try fixture()
        for order in [[3, 9], [9, 3]] {
            var list = initial
            list["profiles"] = ["version": 0, "items": [SyncJSON]()] as SyncJSON
            for version in order {
                var source = recovered(main, local: "9", name: "Name \(version)")
                source["settings"] = ["quality": version, "local": 9]
                source["max_content_rating"] = version == 3 ? "PG" : "R"
                var held: SyncJSON = ["version": version, "participating": true, "max_profiles": 4, "edits_token": "",
                                      "items": [source], "local_only": [SyncJSON](), "deleted_here": [SyncJSON]()]
                if version == 9 && order.first == 3 {
                    held["overrides"] = [["sync_id": main, "field": "max_content_rating", "value": "R"]]
                }
                var draft = try SyncProfiles(account: account, list: list, held: held, excluded: ["local"], review: true)
                try draft.prepareChoice()
                try draft.commit(to: &list)
                var set = list.mergeMap("profiles")
                set["version"] = 100
                list["profiles"] = set
            }
            let item = try XCTUnwrap(list.mergeMap("profiles").mergeRows("items").first)
            XCTAssertEqual(item.profileName, "Name 9")
            XCTAssertEqual(item["recovered_version"] as? Int, 9)
            XCTAssertEqual(item["max_content_rating"] as? String, order.first == 3 ? "PG" : "R")
            XCTAssertEqual(item["settings"] as? [String: String], ["quality": "9"])
        }
    }

    func testThirdRecoveryPreservesStricterChildRatingAndSettingResetInOutgoingSet() throws {
        let (account, initial, _) = try fixture()
        var list = initial
        list["profiles"] = ["version": 0, "items": [SyncJSON]()] as SyncJSON
        let original = "2026-01-01T00:00:00.000Z"
        let edit = "2026-01-02T00:00:00.000Z"
        for version in [3, 9, 12] {
            let primary = recovered(main, local: "9", name: "Parent")
            var child = recovered(kids, local: "10", name: "Kids \(version)")
            child["max_content_rating"] = "PG-13"
            child["settings"] = ["quality": version, "language": "en"] as SyncJSON
            let held: SyncJSON = ["version": version, "participating": true, "max_profiles": 4, "edits_token": "",
                                  "items": [primary, child], "local_only": [SyncJSON](), "deleted_here": [SyncJSON]()]
            var draft = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: true)
            if version == 3 {
                var imported = draft.items[1]
                XCTAssertEqual(imported.stamp("recovered.settings.quality"), imported.stamp("settings.quality"))
                XCTAssertFalse(imported.stamp("recovered.settings.quality").isEmpty)
                // Simulate a legacy import and a subsequent rating edit plus
                // an explicit reset. Both changes predate the next source.
                imported["changed"] = [
                    "recovered_version": original, "max_content_rating": edit,
                    "settings.language": edit, "settings.quality": original, "name": original
                ]
                imported["max_content_rating"] = "G"
                imported["settings"] = ["quality": "3", "language": ""]
                draft.items[1] = imported
            }
            try draft.prepareChoice()
            try draft.commit(to: &list)
            if version > 3 {
                let item = draft.items[1]
                XCTAssertEqual(item["recovered_version"] as? Int, version)
                XCTAssertEqual(item.stamp("recovered.max_content_rating"), original)
                XCTAssertEqual(item.stamp("max_content_rating"), edit)
                XCTAssertEqual(item.stamp("recovered.settings.language"), original)
                XCTAssertEqual(item.stamp("settings.language"), edit)
                XCTAssertEqual(item.stamp("recovered.settings.quality"), item.stamp("settings.quality"))
                let sent = try XCTUnwrap(draft.body().mergeMap("set").mergeRows("selected").last)
                XCTAssertEqual(sent.profileName, "Kids \(version)")
                XCTAssertEqual(sent["max_content_rating"] as? String, "G")
                XCTAssertEqual(sent["settings"] as? [String: Int], ["quality": version])
                XCTAssertEqual(sent["settings_reset"] as? [String], ["language"])
            }
        }
    }

    func testRecoveryLeavesUnchangedStampsForPeerEditsAndProtectsAnOlderServerPIN() throws {
        let (account, initial, _) = try fixture()
        let source = recovered(main, local: "9", name: "Sam")
        let first = "2026-01-01T00:00:00.000Z"
        let later = "2026-01-02T00:00:00.000Z"
        let last = "9999-12-31T23:59:59.999Z"
        var row = source
        row["added_at"] = first
        row["pin"] = ["clear": true]
        row["settings"] = ["quality": "3"]
        row["recovered_version"] = 3
        row["changed"] = ["recovered_version": first, "settings.quality": first,
                          "max_content_rating": first, "requests_blocked": last]
        var list = initial
        list["profiles"] = ["items": [row], "main": main, "version": 3] as SyncJSON
        var held: SyncJSON = ["version": 9, "participating": true, "max_profiles": 4, "edits_token": "",
                              "items": [source], "local_only": [SyncJSON](), "deleted_here": [SyncJSON]()]
        var draft = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: true)
        try draft.prepareChoice()
        try draft.commit(to: &list)
        row["settings"] = ["quality": ""]
        row["max_content_rating"] = "G"
        row["changed"] = ["recovered_version": first, "settings.quality": later, "max_content_rating": later]
        let peer: SyncJSON = ["items": [row], "main": main, "version": 4]
        let current = list.mergeMap("profiles")
        for (a, b) in [(peer, current), (current, peer)] {
            list["profiles"] = try SyncMerge.profiles(a, b, [:])
            held["version"] = 12
            draft = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: true)
            XCTAssertEqual(draft.items[0]["max_content_rating"] as? String, "G")
            XCTAssertEqual(draft.items[0].stamp("requests_blocked"), last)
            XCTAssertEqual(draft.items[0].mergeMap("settings")["quality"] as? String, "")
        }
        held["items"] = [recovered(main, local: "9", name: "Sam", protected: true)]
        held["version"] = 2
        draft = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: true)
        XCTAssertThrowsError(try draft.prepareChoice())
        draft.clearPIN.insert(main)
        try draft.prepareChoice()
        try draft.commit(to: &list)
        var replay = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: false)
        XCTAssertThrowsError(try replay.body())
        replay.approvedLocalClears = draft.approvedLocalClears
        XCTAssertNoThrow(try replay.body())
    }

    func testBringingChildRequiresSourceDigestAndRetainsLimitsAndPortableSettings() throws {
        let (account, list, held) = try fixture(active: true)
        var draft = try SyncProfiles(account: account, list: list, held: held, excluded: ["local"], review: true)
        var source = recovered(kids, local: "11", name: "Guest", protected: true)
        source["sync_id"] = nil
        source["picture"] = nil
        XCTAssertThrowsError(try draft.add(source))
        let original = "sha256:" + String(repeating: "a", count: 64)
        source["picture"] = original
        source["settings"] = ["quality": 3, "local": 77]
        source["_setting_texts"] = ["quality": "3.0e0", "local": "77"]
        try draft.add(source)
        let imported = try XCTUnwrap(draft.items.last)
        XCTAssertEqual(imported["picture"] as? String, original)
        XCTAssertEqual(imported["is_child"] as? Bool, true)
        XCTAssertEqual(imported["max_advisory_age"] as? Int, 9)
        XCTAssertEqual(imported["requests_blocked"] as? Bool, true)
        XCTAssertEqual(imported["settings"] as? [String: String], ["quality": "3.0e0"])
        XCTAssertTrue(imported.requiresPINRecovery)
        XCTAssertEqual(draft.matches[imported.sharedID], "11")
    }

    func testProtectedMatchClearCannotBeReplayedAgainstAnotherLocalProfile() throws {
        let (account, list, held) = try fixture()
        var draft = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: true)
        draft.items[0].setSharedPIN(["clear": true])
        XCTAssertThrowsError(try draft.prepareChoice())
        draft.clearPIN.insert(main)
        try draft.prepareChoice()
        XCTAssertNoThrow(try draft.body())
        draft.changeMatch(main, to: nil)
        draft.changeMatch(main, to: "9")
        XCTAssertFalse(draft.clearPIN.contains(main))
        XCTAssertThrowsError(try draft.body())
    }

    func testChildLibraryChoiceIsExplicitAndAppliesOnlyToTheVerifiedChild() throws {
        let (account, list, held) = try fixture(active: true)
        var draft = try SyncProfiles(account: account, list: list, held: held, excluded: [], review: true)
        var row = recovered(kids, local: "10", name: "Kids")
        row["library_restrictions_enabled"] = true
        row["allowed_library_ids"] = [String]()
        let waiting = SyncLibraryChoice.waiting(in: [row], draft: draft)
        XCTAssertEqual(waiting.map(\.local), ["10"])
        XCTAssertThrowsError(try SyncLibraryChoice.body([], available: ["1"]))
        XCTAssertThrowsError(try SyncLibraryChoice.body(["2"], available: ["1"]))
        let patch = try SyncLibraryChoice.body(["1"], available: ["1", "2"])
        XCTAssertEqual(patch["allowed_library_ids"] as? [String], ["1"])
        XCTAssertEqual(patch["library_restrictions_enabled"] as? Bool, true)
        row["allowed_library_ids"] = ["1"]
        XCTAssertTrue(SyncLibraryChoice.waiting(in: [row], draft: draft).isEmpty)
        row["allowed_library_ids"] = [String]()
        draft.selection.remove(kids)
        XCTAssertTrue(SyncLibraryChoice.waiting(in: [row], draft: draft).isEmpty)
        draft.selection.insert(kids)
        row["id"] = "11"
        XCTAssertTrue(SyncLibraryChoice.waiting(in: [row], draft: draft).isEmpty)
    }

    func testRawLocalAndOwnerValuesKeepDistinctJSONTextWhenAdopted() throws {
        let bytes = Data(#"{"items":[],"local_only":[{"settings":{"k":1.00}}],"overrides":[{"field":"settings.quality","value":3e0}]}"#.utf8)
        let held = try SyncProfilesTexts.decode(bytes)
        XCTAssertEqual(held.mergeRows("local_only").first?.mergeMap("_setting_texts")["k"] as? String, "1.00")
        XCTAssertEqual(held.mergeRows("overrides").first?["_value_text"] as? String, "3e0")
        let (account, list, initial) = try fixture(active: true)
        var state = initial
        var row = try XCTUnwrap(held.mergeRows("overrides").first)
        row["sync_id"] = main
        state["overrides"] = [row]
        var draft = try SyncProfiles(account: account, list: list, held: state, excluded: [], review: true)
        draft.adoptOverrides.insert(main + "/settings.quality")
        try draft.prepareChoice()
        XCTAssertEqual(draft.items[0].mergeMap("settings")["quality"] as? String, "3e0")
    }
}
#endif
