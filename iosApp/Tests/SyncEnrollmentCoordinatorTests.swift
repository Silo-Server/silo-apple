#if !os(tvOS)
import XCTest
@testable import Silo

@MainActor
final class SyncEnrollmentCoordinatorTests: XCTestCase {
    private typealias Coordinator = SyncEnrollmentCoordinator

    /// Each successful enrollment saves the same membership and epoch the
    /// real server flow would have committed before returning its scope.
    @MainActor private final class Fixture {
        let store: SyncStore
        let logins: [Account]
        let servers: [ServerEntry]
        var calls = [String]()
        var failures = [String: SyncFailure]()
        var results = [String: Coordinator.ProfileOutcome]()
        var profileErrors = [String: SyncFailure]()
        var consent = [String: Bool]()
        var activationError: SyncFailure?
        var passwordOnly = Set<String>()
        var missing = Set<String>()
        var wrongEpoch = Set<String>()
        var expectedReview: SyncReplacement.Review?

        init(_ users: [String], enabled: Bool = false) throws {
            store = SyncStore(vault: try .fresh(), persist: { _ in })
            servers = users.map { user in
                ServerEntry(id: user, url: "https://\(user).example.org", fetchedName: user,
                            lastUsedAt: Date(), verifiedServerId: user)
            }
            logins = servers.map { server in
                Account(localAccountId: server.id, serverId: server.id, origin: server.url, serverUserId: server.id,
                        username: server.id, accessToken: "synthetic", refreshToken: nil, epoch: UUID())
            }
            if enabled { try enable() }
        }

        func enable() throws {
            var state = try XCTUnwrap(store.vault)
            state.remote = .init(store: "https://example.org", record: Data(), token: Data(), wrappingKey: Data(),
                                 listKey: Data(), epoch: 1, version: 1)
            try store.save(state)
        }

        func add(_ row: SyncEnrollmentAccountRow) throws -> String? {
            let user = row.id
            guard !missing.contains(user) else { return nil }
            let scope = user + "/" + user
            var state = try XCTUnwrap(store.vault)
            var list = try state.list
            var member: SyncJSON = ["account_id": user, "added_at": "join"]
            member["uses_profiles"] = consent[user]
            let server: SyncJSON = ["server_id": user, "addresses": [["url": row.origin]], "accounts": [member]]
            list["servers"] = try list.syncObjects("servers") + [server]
            state.listBytes = try list.syncData
            if state.sessionEpochs == nil { state.sessionEpochs = [:] }
            state.sessionEpochs?[scope] = wrongEpoch.contains(user) ? UUID() : row.selection.epoch
            try store.save(state)
            return passwordOnly.contains(user) ? nil : scope
        }

        func make(_ entry: Coordinator.Entry = .existingAccounts, active: String? = nil) throws -> Coordinator {
            let model = Coordinator(entry: entry, store: store, base: "https://example.org", enrollAccount: { row, pin, review in
                self.calls.append("join:" + row.id)
                if let failure = self.failures[row.id] {
                    if failure == .personKeyConflict {
                        self.store.keyReview = self.expectedReview
                        guard review == self.expectedReview else { throw failure }
                    } else if failure != .profilePINRequired || pin != "1234" { throw failure }
                }
                return try self.add(row)
            }, enableSync: { base in
                XCTAssertEqual(base, "https://example.org")
                self.calls.append("enable")
                if let error = self.activationError { throw error }
                try self.enable()
            }, applyProfileChoice: { target, login, _ in
                XCTAssertEqual(login.user, target.account)
                self.calls.append("profiles:" + login.id)
                if let error = self.profileErrors[login.id] { throw error }
                return self.results[login.id] ?? .synced
            }, chooseSeparate: { _, login in
                self.calls.append("separate:" + login.id)
            }, addPasskey: {
                self.calls.append("passkey")
                throw SyncFailure.unsupported
            })
            try model.prepare(accounts: logins, servers: servers, activeID: active)
            return model
        }
    }

    func testPartialBatchActivatesOnceBeforeProfilesAndBindsPINRetryToOneLogin() async throws {
        let fixture = try Fixture(["a", "b", "c", "d"])
        fixture.failures["b"] = .profilePINRequired
        fixture.passwordOnly = ["a"]
        let model = try fixture.make(active: "c")
        XCTAssertTrue(model.syncProfiles)
        model.select("d", included: false)
        await model.enroll()
        XCTAssertEqual(fixture.calls, ["join:c", "join:a", "join:b", "enable", "profiles:c", "profiles:a"])
        XCTAssertEqual(model.memberships, ["a": .enrolled, "b": .requiresPIN, "c": .enrolled, "d": .skipped])
        XCTAssertEqual(model.step, .resolving)
        let b = try XCTUnwrap(model.plan?.rows.first { $0.id == "b" })
        await model.retry(b, pin: "1234")
        XCTAssertEqual(fixture.calls.suffix(2), ["join:b", "profiles:b"])
        XCTAssertEqual(fixture.calls.filter { $0 == "enable" }.count, 1)
        XCTAssertEqual(model.step, .backup)
        do { try await model.addPasskey(); XCTFail() } catch SyncFailure.unsupported {}
        XCTAssertEqual(fixture.calls.last, "passkey")
    }

    func testMissingPasswordMembershipAndReplacedEpochCannotActivateEmptyList() async throws {
        let fixture = try Fixture(["a", "b"])
        fixture.wrongEpoch.insert("a")
        fixture.missing.insert("b")
        let model = try fixture.make()
        await model.enroll()
        XCTAssertEqual(model.memberships, ["a": .changed, "b": .changed])
        XCTAssertFalse(fixture.store.enabled)
        XCTAssertEqual(model.step, .resolving)
        model.finishResolution()
        XCTAssertEqual(model.step, .dismissed)
    }

    func testDenialRenewalAndOfflineFailureKeepOtherRowsAndPendingProfileJoins() async throws {
        let fixture = try Fixture(["a", "b", "c", "d"])
        fixture.failures = ["a": .server(403), "b": .sessionCannotManageKeys, "c": .unavailable]
        fixture.results["d"] = .reviewRequired
        let model = try fixture.make()
        await model.enroll()
        XCTAssertEqual(model.memberships, ["a": .denied, "b": .requiresRenewal, "c": .unavailable, "d": .enrolled])
        XCTAssertEqual(model.profiles["d"], .reviewRequired)
        let rows = try XCTUnwrap(model.plan?.selected)
        XCTAssertNil(model.resume(for: rows[0]))
        let resume = try XCTUnwrap(model.resume(for: rows[1]))
        XCTAssertEqual(resume.login.id, "b")
        XCTAssertEqual(resume.remaining.map(\.id), ["a", "c"])
        XCTAssertEqual(resume.profiles, ["d/d": "join"])
        model.finishResolution()
        XCTAssertEqual(model.step, .backup)
    }

    func testConflictRequiresExactReviewAfterLaterRowsHaveEnrolled() async throws {
        let fixture = try Fixture(["a", "b"], enabled: true)
        let epoch = try XCTUnwrap(fixture.logins[0].epoch)
        let review = SyncReplacement.Review(scope: "a/a", epoch: epoch, join: nil, serverKey: "held")
        fixture.expectedReview = review
        fixture.failures["a"] = .personKeyConflict
        let model = try fixture.make()
        await model.enroll()
        XCTAssertNil(fixture.store.keyReview)
        XCTAssertEqual(model.memberships["a"], .keyConflict(review))
        XCTAssertEqual(model.memberships["b"], .enrolled)
        let row = try XCTUnwrap(model.plan?.selected.first)
        await model.retry(row)
        await model.retry(row, replacement: .init(scope: "a/a", epoch: epoch, join: nil, serverKey: "changed"))
        XCTAssertEqual(fixture.calls, ["join:a", "join:b", "profiles:b"])
        await model.retry(row, replacement: review)
        XCTAssertEqual(model.step, .completed)
        XCTAssertFalse(model.enabledHere)
        XCTAssertEqual(fixture.calls.suffix(2), ["join:a", "profiles:a"])
    }

    func testOptOutSetsOnlyUndecidedAndExistingConsentIsPreserved() async throws {
        let fixture = try Fixture(["a", "b", "c"])
        fixture.consent = ["a": true, "c": false]
        let model = try fixture.make()
        model.syncProfiles = false
        await model.enroll()
        XCTAssertEqual(fixture.calls, ["join:a", "join:b", "join:c", "enable", "separate:b"])
        XCTAssertEqual(model.profiles, ["a": .synced, "b": .separate, "c": .separate])
        XCTAssertEqual(model.step, .backup)
    }

    func testProfileFailuresRemainPerAccountAndDoNotUndoActivation() async throws {
        let fixture = try Fixture(["a", "b", "c", "d", "e"])
        fixture.profileErrors = ["a": .unsupported, "b": .unavailable, "c": .profilePINRequired]
        fixture.results = ["d": .awaitingLibraries]
        let model = try fixture.make()
        await model.enroll()
        XCTAssertTrue(fixture.store.enabled)
        XCTAssertEqual(model.step, .resolving)
        XCTAssertEqual(model.profiles, ["a": .unsupported, "b": .unavailable, "c": .requiresPIN,
                                         "d": .awaitingLibraries, "e": .synced])
        model.finishResolution()
        XCTAssertEqual(model.step, .backup)
    }

    func testFirstLoginOnlyEnrollsThatEpochAndActivationRetryKeepsEnrollment() async throws {
        let fixture = try Fixture(["a", "b"])
        fixture.activationError = .unavailable
        let model = try fixture.make(.firstLogin(.init(fixture.logins[1])))
        await model.enroll()
        XCTAssertEqual(fixture.calls, ["join:b", "enable"])
        XCTAssertEqual(model.activationFailure, .unavailable)
        fixture.activationError = nil
        await model.retryActivation()
        XCTAssertEqual(fixture.calls, ["join:b", "enable", "enable", "profiles:b"])
        XCTAssertEqual(model.step, .backup)
        var stale = fixture.logins[0]
        stale.epoch = UUID()
        XCTAssertThrowsError(try fixture.make(.addAccount(.init(stale))))
        let add = try fixture.make(.addAccount(.init(fixture.logins[0])))
        await add.enroll()
        XCTAssertEqual(add.step, .completed)
        XCTAssertEqual(fixture.calls.suffix(2), ["join:a", "profiles:a"])
    }

    func testRetryDeliversCommittedProfileChoiceWithoutEnrollingOrEnablingAgain() async throws {
        let fixture = try Fixture(["a"])
        fixture.profileErrors["a"] = .unavailable
        let model = try fixture.make()
        await model.enroll()
        XCTAssertEqual(model.profiles["a"], .unavailable)
        var vault = try XCTUnwrap(fixture.store.vault)
        var list = try vault.list
        let target = try XCTUnwrap(fixture.store.accounts.first)
        var entry = try list.profileAccount(target)
        entry["uses_profiles"] = true
        try list.replaceProfileAccount(target, entry)
        vault.listBytes = try list.syncData
        try fixture.store.save(vault)
        fixture.profileErrors["a"] = nil
        await model.retry(try XCTUnwrap(model.plan?.selected.first))
        XCTAssertEqual(fixture.calls, ["join:a", "enable", "profiles:a", "profiles:a"])
        XCTAssertEqual(model.step, .backup)
    }

    func testExistingLocalListCanActivateEvenIfNewLoginFails() async throws {
        let fixture = try Fixture(["a", "b"])
        let initial = try fixture.make()
        _ = try fixture.add(XCTUnwrap(initial.plan?.selected.first))
        fixture.failures["b"] = .server(403)
        let model = try fixture.make()
        await model.enroll()
        XCTAssertEqual(fixture.calls, ["join:b", "enable"])
        XCTAssertTrue(model.enabledHere)
        XCTAssertEqual(model.step, .resolving)
    }

    func testResumePreservesProfilePreferenceAndReturnsToBackupWhenEnabledHere() async throws {
        let fixture = try Fixture(["a", "b"])
        fixture.failures["b"] = .renewSignIn
        let first = try fixture.make()
        first.syncProfiles = false
        await first.enroll()
        XCTAssertTrue(first.enabledHere)
        XCTAssertEqual(first.step, .resolving)
        let rowB = try XCTUnwrap(first.plan?.selected.first { $0.id == "b" })
        let resume = try XCTUnwrap(first.resume(for: rowB))
        XCTAssertFalse(resume.syncProfiles)
        XCTAssertTrue(resume.enabledHere)

        var renewedB = fixture.logins[1]
        renewedB.epoch = UUID()
        let renewed = try XCTUnwrap(resume.renewed(with: renewedB))
        XCTAssertFalse(renewed.syncProfiles)
        XCTAssertTrue(renewed.enabledHere)

        fixture.failures["b"] = nil
        let resumed = Coordinator(entry: .resume(renewed), store: fixture.store, base: "https://example.org",
            enrollAccount: { row, _, _ in
                fixture.calls.append("join:" + row.id)
                return try fixture.add(row)
            },
            enableSync: { _ in XCTFail("Sync is already enabled") },
            applyProfileChoice: { _, _, _ in XCTFail("syncProfiles was opted out"); return .synced },
            chooseSeparate: { _, login in fixture.calls.append("separate:" + login.id) })
        try resumed.prepare(accounts: [fixture.logins[0], renewedB], servers: fixture.servers, activeID: "a")
        await resumed.enroll()
        XCTAssertEqual(resumed.step, .backup)
        XCTAssertEqual(fixture.calls.suffix(2), ["join:b", "separate:b"])
        XCTAssertFalse(resumed.hasUnresolvedIssues)
        XCTAssertTrue(resumed.allMembershipsEnrolled)
    }

    func testCommittedProfileDeliveryConflictRoutesToRetryableUnavailableInsteadOfReview() async throws {
        let fixture = try Fixture(["a"])
        let model = Coordinator(entry: .existingAccounts, store: fixture.store, base: "https://example.org",
            enrollAccount: { row, _, _ in try fixture.add(row) },
            enableSync: { _ in try fixture.enable() },
            applyProfileChoice: { target, _, _ in
                var vault = try XCTUnwrap(fixture.store.vault)
                var list = try vault.list
                var entry = try list.profileAccount(target)
                entry["uses_profiles"] = true
                try list.replaceProfileAccount(target, entry)
                vault.listBytes = try list.syncData
                try fixture.store.save(vault)
                throw SyncFailure.server(409)
            })
        try model.prepare(accounts: fixture.logins, servers: fixture.servers, activeID: "a")
        await model.enroll()
        XCTAssertEqual(model.profiles["a"], .unavailable)
        XCTAssertEqual(model.step, .resolving)
        XCTAssertTrue(model.hasUnresolvedIssues)
        XCTAssertTrue(model.allMembershipsEnrolled)
    }

    func testEnrollmentPreservesSpecificMembershipFailureAndDebugDiagnostic() async throws {
        let fixture = try Fixture(["a", "b"])
        fixture.failures = ["a": .serverKeyChanged, "b": .primaryRequired]
        let model = try fixture.make()
        fixture.store.markActivation("E01")
        await model.enroll()
        XCTAssertEqual(model.memberships, ["a": .unavailable, "b": .unavailable])
        XCTAssertEqual(model.membershipFailures["a"], .serverKeyChanged)
        XCTAssertEqual(model.membershipFailures["b"], .primaryRequired)
        #if DEBUG
        XCTAssertEqual(fixture.store.activationDiagnostic, "SYNC-E01-primaryRequired")
        #endif
        fixture.failures["a"] = nil
        let rowA = try XCTUnwrap(model.plan?.selected.first { $0.id == "a" })
        await model.retry(rowA)
        XCTAssertEqual(model.memberships["a"], .enrolled)
        XCTAssertNil(model.membershipFailures["a"])
    }

    func testResumeRestoresPendingProfilesWithoutReenrollingAndInterruptionRetainsBackup() async throws {
        let fixture = try Fixture(["a", "b"])
        fixture.results["a"] = .reviewRequired
        fixture.failures["b"] = .renewSignIn
        let first = try fixture.make()
        await first.enroll()
        XCTAssertEqual(first.memberships["a"], .enrolled)
        XCTAssertEqual(first.profiles["a"], .reviewRequired)
        XCTAssertEqual(first.memberships["b"], .requiresRenewal)
        XCTAssertTrue(first.enabledHere)
        let rowB = try XCTUnwrap(first.plan?.selected.first { $0.id == "b" })
        let resume = try XCTUnwrap(first.resume(for: rowB))
        XCTAssertEqual(resume.profiles, ["a/a": "join"])
        XCTAssertTrue(resume.remaining.isEmpty)

        var renewedB = fixture.logins[1]
        renewedB.epoch = UUID()
        let renewed = try XCTUnwrap(resume.renewed(with: renewedB))
        fixture.failures["b"] = nil
        fixture.calls.removeAll()

        let resumed = Coordinator(entry: .resume(renewed), store: fixture.store, base: "https://example.org",
            enrollAccount: { row, _, _ in
                fixture.calls.append("join:" + row.id)
                return try fixture.add(row)
            },
            enableSync: { _ in XCTFail("Sync is already enabled") },
            applyProfileChoice: { target, login, _ in
                fixture.calls.append("profiles:" + login.id)
                return login.id == "a" ? .reviewRequired : .synced
            },
            chooseSeparate: { _, _ in XCTFail() })
        try resumed.prepare(accounts: [fixture.logins[0], renewedB], servers: fixture.servers, activeID: "a")
        XCTAssertEqual(resumed.memberships["a"], .enrolled)
        XCTAssertEqual(Set(resumed.trackedRows.map(\.id)), Set(["a", "b"]))
        await resumed.enroll()
        // Account a must not be re-enrolled, yet its pending profile choice is restored for resolution.
        XCTAssertEqual(fixture.calls, ["join:b", "profiles:a", "profiles:b"])
        XCTAssertEqual(resumed.step, .resolving)
        XCTAssertEqual(resumed.profiles["a"], .reviewRequired)
        XCTAssertEqual(resumed.profiles["b"], .synced)
        let rowA = try XCTUnwrap(resumed.trackedRows.first { $0.id == "a" })
        resumed.reviewed(rowA, outcome: .synced)
        XCTAssertFalse(resumed.hasUnresolvedIssues)
        resumed.finishResolution()
        XCTAssertEqual(resumed.step, .backup)
    }

    func testRecoverFromInterruptionMarksUnprocessedProfilesRetryableAndReachesBackup() async throws {
        let fixture = try Fixture(["a", "b"])
        var task: Task<Void, Never>?
        let model = Coordinator(entry: .existingAccounts, store: fixture.store, base: "https://example.org",
            enrollAccount: { row, _, _ in
                fixture.calls.append("join:" + row.id)
                return try fixture.add(row)
            },
            enableSync: { _ in
                fixture.calls.append("enable")
                try fixture.enable()
            },
            applyProfileChoice: { _, login, _ in
                fixture.calls.append("profiles:" + login.id)
                if login.id == "a" {
                    // Simulate backgrounding immediately after row "a" finishes its profile step,
                    // cancelling the loop before row "b" is processed.
                    task?.cancel()
                }
                return .synced
            },
            chooseSeparate: { _, _ in XCTFail() })
        try model.prepare(accounts: fixture.logins, servers: fixture.servers, activeID: "a")
        task = Task { await model.enroll() }
        await task?.value
        XCTAssertTrue(model.enabledHere)
        XCTAssertEqual(model.step, .resolving)
        XCTAssertEqual(model.profiles["a"], .synced)
        XCTAssertEqual(model.profiles["b"], .unavailable)
        let rowB = try XCTUnwrap(model.trackedRows.first { $0.id == "b" })
        await model.retry(rowB)
        XCTAssertEqual(model.profiles["b"], .synced)
        XCTAssertEqual(model.step, .backup)
    }

    func testResumePreservesFailedCommittedProfileDeliveryForRetry() async throws {
        let fixture = try Fixture(["a", "b"])
        fixture.failures["b"] = .renewSignIn
        let first = Coordinator(entry: .existingAccounts, store: fixture.store, base: "https://example.org",
            enrollAccount: { row, _, _ in
                fixture.calls.append("join:" + row.id)
                if let failure = fixture.failures[row.id] { throw failure }
                return try fixture.add(row)
            },
            enableSync: { _ in
                fixture.calls.append("enable")
                try fixture.enable()
            },
            applyProfileChoice: { target, login, _ in
                fixture.calls.append("profiles:" + login.id)
                // Commit consent on account "a", then fail delivery so it stays retryable.
                if login.id == "a" {
                    var vault = try XCTUnwrap(fixture.store.vault)
                    var list = try vault.list
                    var entry = try list.profileAccount(target)
                    entry["uses_profiles"] = true
                    try list.replaceProfileAccount(target, entry)
                    vault.listBytes = try list.syncData
                    try fixture.store.save(vault)
                    throw SyncFailure.unavailable
                }
                return .synced
            },
            chooseSeparate: { _, _ in XCTFail() })
        try first.prepare(accounts: fixture.logins, servers: fixture.servers, activeID: "a")
        await first.enroll()
        XCTAssertEqual(first.memberships["a"], .enrolled)
        XCTAssertEqual(first.profiles["a"], .unavailable)
        XCTAssertEqual(first.memberships["b"], .requiresRenewal)
        let rowB = try XCTUnwrap(first.trackedRows.first { $0.id == "b" })
        let resume = try XCTUnwrap(first.resume(for: rowB))
        XCTAssertTrue(resume.profiles.isEmpty)
        XCTAssertEqual(resume.deliveries, ["a/a": .init(join: "join", outcome: .unavailable)])

        var renewedB = fixture.logins[1]
        renewedB.epoch = UUID()
        let renewed = try XCTUnwrap(resume.renewed(with: renewedB))
        fixture.failures["b"] = nil
        fixture.calls.removeAll()

        let resumed = Coordinator(entry: .resume(renewed), store: fixture.store, base: "https://example.org",
            enrollAccount: { row, _, _ in
                fixture.calls.append("join:" + row.id)
                return try fixture.add(row)
            },
            enableSync: { _ in XCTFail("Sync is already enabled") },
            applyProfileChoice: { _, login, _ in
                fixture.calls.append("profiles:" + login.id)
                return .synced
            },
            chooseSeparate: { _, _ in XCTFail() })
        try resumed.prepare(accounts: [fixture.logins[0], renewedB], servers: fixture.servers, activeID: "a")
        XCTAssertEqual(resumed.memberships["a"], .enrolled)
        XCTAssertEqual(resumed.profiles["a"], .unavailable)
        await resumed.enroll()
        // Account "a" keeps its retryable delivery failure instead of being treated as synced.
        XCTAssertEqual(fixture.calls, ["join:b", "profiles:b"])
        XCTAssertEqual(resumed.step, .resolving)
        XCTAssertEqual(resumed.profiles["a"], .unavailable)
        XCTAssertEqual(resumed.profiles["b"], .synced)
        let rowA = try XCTUnwrap(resumed.trackedRows.first { $0.id == "a" })
        await resumed.retry(rowA)
        XCTAssertEqual(fixture.calls.last, "profiles:a")
        XCTAssertEqual(resumed.profiles["a"], .synced)
        XCTAssertEqual(resumed.step, .backup)
    }

    func testInterruptedMembershipRetryPreservesActionableOutcome() async throws {
        let fixture = try Fixture(["a", "b"])
        fixture.failures["b"] = .profilePINRequired
        var retryTask: Task<Void, Never>?
        var cancelNextB = false
        let model = Coordinator(entry: .existingAccounts, store: fixture.store, base: "https://example.org",
            enrollAccount: { row, pin, _ in
                if row.id == "b" {
                    if cancelNextB {
                        cancelNextB = false
                        retryTask?.cancel()
                        throw CancellationError()
                    }
                    if pin != "1234" { throw SyncFailure.profilePINRequired }
                }
                return try fixture.add(row)
            },
            enableSync: { _ in try fixture.enable() },
            applyProfileChoice: { _, _, _ in .synced },
            chooseSeparate: { _, _ in XCTFail() })
        try model.prepare(accounts: fixture.logins, servers: fixture.servers, activeID: "a")
        await model.enroll()
        XCTAssertTrue(model.enabledHere)
        XCTAssertEqual(model.step, .resolving)
        XCTAssertEqual(model.memberships["b"], .requiresPIN)

        let rowB = try XCTUnwrap(model.trackedRows.first { $0.id == "b" })
        cancelNextB = true
        retryTask = Task { await model.retry(rowB, pin: "1234") }
        await retryTask?.value
        // Background cancellation must preserve `.requiresPIN` rather than turning row "b" into `.skipped`.
        XCTAssertEqual(model.step, .resolving)
        XCTAssertEqual(model.memberships["b"], .requiresPIN)

        await model.retry(rowB, pin: "1234")
        XCTAssertEqual(model.memberships["b"], .enrolled)
        XCTAssertEqual(model.profiles["b"], .synced)
        XCTAssertEqual(model.step, .backup)
    }
}
#endif
