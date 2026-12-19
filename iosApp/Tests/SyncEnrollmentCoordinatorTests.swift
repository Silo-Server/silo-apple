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
        var consent = [String: Bool]()
        var activationError: SyncFailure?
        var passwordOnly = Set<String>()
        var missing = Set<String>()
        var wrongEpoch = Set<String>()
        var expectedReview: SyncReplacement.Review?
        var observeProgress: (() -> Void)?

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
                self.observeProgress?()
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
                self.observeProgress?()
                if let error = self.activationError { throw error }
                try self.enable()
            }, addPasskey: {
                self.calls.append("passkey")
                throw SyncFailure.unsupported
            })
            try model.prepare(accounts: logins, servers: servers, activeID: active)
            return model
        }
    }

    func testProgressFollowsTheSelectedAccountOnRetryAndClearsDuringSave() async throws {
        let fixture = try Fixture(["a", "b", "c"])
        fixture.failures["a"] = .unavailable
        let model = try fixture.make()
        model.select("b", included: false)
        var positions: [Int?] = []
        fixture.observeProgress = { [weak model] in positions.append(model?.progress(limit: 1).index) }
        await model.enroll()
        XCTAssertEqual(positions, [0, 1, nil])
        fixture.failures["a"] = nil
        await model.retry(try XCTUnwrap(model.trackedRows.first))
        XCTAssertEqual(positions, [0, 1, nil, 0])
        XCTAssertNil(model.progress(limit: 1).index)
    }

    func testProgressKeepsCurrentLoginInViewAndShowsEarlyFailuresDuringSave() async throws {
        let fixture = try Fixture(["a", "b", "c", "d", "e"])
        fixture.failures = ["a": .unavailable, "b": .renewSignIn]
        let model = try fixture.make()
        var compact = [[String]]()
        var saving: Coordinator.Progress?
        fixture.observeProgress = { [weak model] in
            guard let model else { return }
            compact.append(model.progress(limit: 1).rows.map(\.id))
            if model.currentRow == nil { saving = model.progress(limit: 3) }
        }
        await model.enroll()
        XCTAssertEqual(compact, [["a"], ["b"], ["c"], ["d"], ["e"], ["a"]])
        XCTAssertEqual(saving?.rows.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(saving?.attention, 2)
        XCTAssertEqual(saving?.total, 5)
    }

    func testPartialBatchActivatesOnceAndBindsPINRetryToOneLogin() async throws {
        let fixture = try Fixture(["a", "b", "c", "d"])
        fixture.failures["b"] = .profilePINRequired
        fixture.passwordOnly = ["a"]
        let model = try fixture.make(active: "c")
        model.select("d", included: false)
        await model.enroll()
        XCTAssertEqual(fixture.calls, ["join:c", "join:a", "join:b", "enable"])
        XCTAssertEqual(model.memberships, ["a": .addressOnly, "b": .requiresPIN, "c": .enrolled, "d": .skipped])
        XCTAssertEqual(model.step, .resolving)
        let b = try XCTUnwrap(model.plan?.rows.first { $0.id == "b" })
        await model.retry(b, pin: "1234")
        XCTAssertEqual(fixture.calls.last, "join:b")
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

    func testDenialAndOfflineFailureSurviveRenewalWithoutResubmittingOtherAccounts() async throws {
        let fixture = try Fixture(["a", "b", "c", "d"])
        fixture.failures = ["a": .server(403), "b": .sessionCannotManageKeys, "c": .unavailable]
        let model = try fixture.make()
        await model.enroll()
        XCTAssertEqual(model.memberships, ["a": .denied, "b": .requiresRenewal, "c": .unavailable, "d": .enrolled])
        let rows = try XCTUnwrap(model.plan?.selected)
        XCTAssertNil(model.resume(for: rows[0]))
        let resume = try XCTUnwrap(model.resume(for: rows[1]))
        XCTAssertEqual(resume.login.id, "b")
        XCTAssertTrue(resume.enabledHere)
        let persisted = try JSONDecoder().decode(SyncVault.self, from: JSONEncoder().encode(XCTUnwrap(fixture.store.vault)))
        XCTAssertEqual(persisted.enrollmentIssues?["a"]?.reason, .denied)
        XCTAssertEqual(persisted.enrollmentIssues?["b"]?.reason, .renewal)
        XCTAssertEqual(persisted.enrollmentIssues?["c"]?.reason, .offline)
        var renewed = fixture.logins[1]
        renewed.epoch = UUID()
        let retry = try XCTUnwrap(resume.renewed(with: renewed))
        let next = Coordinator(entry: .resume(retry), store: fixture.store, base: resume.base, enrollAccount: { row, _, _ in
            fixture.calls.append("join:" + row.id)
            return try fixture.add(row)
        })
        try next.prepare(accounts: [renewed] + fixture.logins, servers: fixture.servers, activeID: "d")
        XCTAssertTrue(next.entry.startsImmediately)
        fixture.calls.removeAll()
        await next.enroll()
        XCTAssertEqual(fixture.calls, ["join:b"])
        XCTAssertEqual(next.step, .backup)
        XCTAssertNil(fixture.store.vault?.enrollmentIssues?["b"])
        XCTAssertEqual(fixture.store.vault?.enrollmentIssues?["a"]?.reason, .denied)
        XCTAssertEqual(fixture.store.vault?.enrollmentIssues?["c"]?.reason, .offline)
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
        XCTAssertEqual(fixture.calls, ["join:a", "join:b"])
        await model.retry(row, replacement: review)
        XCTAssertEqual(model.step, .completed)
        XCTAssertFalse(model.enabledHere)
        XCTAssertEqual(fixture.calls.last, "join:a")
    }

    func testEnrollmentLeavesUndecidedProfilesUnsetAndExistingConsentUntouched() async throws {
        let fixture = try Fixture(["a", "b", "c"])
        fixture.consent = ["a": true, "c": false]
        let model = try fixture.make()
        await model.enroll()
        XCTAssertEqual(fixture.calls, ["join:a", "join:b", "join:c", "enable"])
        let members = fixture.store.verifiedAccounts
        XCTAssertEqual(members.first(where: { $0.account == "a" })?.consent, true)
        XCTAssertNil(try XCTUnwrap(members.first(where: { $0.account == "b" })).consent)
        XCTAssertEqual(members.first(where: { $0.account == "c" })?.consent, false)
        XCTAssertEqual(model.step, .backup)
    }

    func testAddBindsOneOfTwoLoginsOnTheSameServerAndRequiresOnlyOneRequest() async throws {
        let fixture = try Fixture(["a"], enabled: true)
        let selected = fixture.logins[0]
        let other = Account(localAccountId: "b", serverId: selected.serverId, origin: selected.origin,
                            serverUserId: "b", username: "Other", accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        let request = Coordinator(entry: .addAccount(.init(selected)), store: fixture.store, enrollAccount: { row, _, _ in
            fixture.calls.append(row.id)
            return try fixture.add(row)
        })
        try request.prepare(accounts: [other, selected], servers: fixture.servers, activeID: other.id)
        XCTAssertTrue(request.entry.startsImmediately)
        XCTAssertEqual(request.trackedRows.map(\.id), [selected.id])
        await request.enroll()
        await request.enroll()
        XCTAssertEqual(fixture.calls, [selected.id])
        XCTAssertEqual(request.step, .completed)
        XCTAssertEqual(fixture.store.accounts.map(\.account), ["a"])
        XCTAssertNil(fixture.store.accounts.first?.consent)
        XCTAssertThrowsError(try fixture.make(.addAccount(.init(selected))))
    }

    func testAddWillNotStartSetupAfterSyncIsTurnedOff() async throws {
        let fixture = try Fixture(["a"], enabled: true)
        let request = try fixture.make(.addAccount(.init(fixture.logins[0])))
        try fixture.store.save(.fresh())
        await request.enroll()
        XCTAssertEqual(request.step, .resolving)
        XCTAssertEqual(request.activationFailure, .changed)
        XCTAssertTrue(fixture.calls.isEmpty)
        XCTAssertThrowsError(try fixture.make(.addAccount(.init(fixture.logins[0]))))
    }

    func testRemovedLocalMembershipCannotLeaveAnEmptyActivationReview() async throws {
        let fixture = try Fixture(["a"])
        let original = try fixture.make()
        _ = try fixture.add(XCTUnwrap(original.trackedRows.first))
        let model = try fixture.make()
        model.select("a", included: false)
        XCTAssertTrue(model.canSubmit)
        try fixture.store.save(.fresh())
        await model.enroll()
        XCTAssertEqual(model.activationFailure, .changed)
        XCTAssertTrue(model.hasUnresolvedIssues)
        XCTAssertTrue(fixture.calls.isEmpty)
    }

    func testRetryRechecksPreviouslyPendingDeliveries() async throws {
        let fixture = try Fixture(["a", "b"], enabled: true)
        var initial = try XCTUnwrap(fixture.store.vault)
        initial.publication = .ordinary
        try fixture.store.save(initial)
        fixture.failures["b"] = .unavailable
        let model = try fixture.make()
        await model.enroll()
        XCTAssertEqual(model.memberships["a"], .publishing)
        var settled = try XCTUnwrap(fixture.store.vault)
        settled.publication = nil
        try fixture.store.save(settled)
        fixture.failures["b"] = nil
        await model.retry(try XCTUnwrap(model.trackedRows.first { $0.id == "b" }))
        XCTAssertEqual(model.memberships["a"], .enrolled)
        XCTAssertEqual(model.step, .completed)
    }

    func testPublishingAnOfflineEditDoesNotClaimSuccess() async throws {
        let fixture = try Fixture(["a"], enabled: true)
        let model = Coordinator(entry: .addAccount(.init(fixture.logins[0])), store: fixture.store,
            enrollAccount: { row, _, _ in
                let result = try fixture.add(row)
                var state = try XCTUnwrap(fixture.store.vault)
                state.publication = .ordinary
                try fixture.store.save(state)
                return result
            })
        try model.prepare(accounts: fixture.logins, servers: fixture.servers, activeID: "a")
        await model.enroll()
        XCTAssertEqual(model.memberships["a"], .publishing)
        XCTAssertEqual(model.progress(limit: 3).attention, 0)
        XCTAssertEqual(model.step, .resolving)
        XCTAssertTrue(model.hasUnresolvedIssues)
    }

    func testFirstLoginOnlyEnrollsThatEpochAndActivationRetryKeepsEnrollment() async throws {
        let fixture = try Fixture(["a", "b"])
        fixture.activationError = .unavailable
        let model = try fixture.make(.firstLogin(.init(fixture.logins[1])))
        XCTAssertFalse(model.entry.startsImmediately)
        await model.enroll()
        XCTAssertEqual(fixture.calls, ["join:b", "enable"])
        XCTAssertEqual(model.activationFailure, .unavailable)
        fixture.activationError = nil
        await model.retryActivation()
        XCTAssertEqual(fixture.calls, ["join:b", "enable", "enable"])
        XCTAssertEqual(model.step, .backup)
        var stale = fixture.logins[0]
        stale.epoch = UUID()
        XCTAssertThrowsError(try fixture.make(.addAccount(.init(stale))))
        let add = try fixture.make(.addAccount(.init(fixture.logins[0])))
        await add.enroll()
        XCTAssertEqual(add.step, .completed)
        XCTAssertEqual(fixture.calls.last, "join:a")
    }

    func testStoreRateLimitKeepsEnrollmentAndDelaysAttestation() async throws {
        let fixture = try Fixture(["a"])
        let now = Date(timeIntervalSince1970: ceil(Date.now.timeIntervalSince1970))
        let bytes = Data(#"{"error":{"code":"rate_limited"}}"#.utf8)
        func refusal(_ path: String, _ delay: String?) -> SyncFailure {
            SyncTransport.serverFailure(path: path, status: 429, bytes: bytes, retryAfter: delay, now: now)
        }
        let failure = refusal("/v1/records/create", "3600")
        XCTAssertEqual(failure, .rateLimited(until: now.addingTimeInterval(3600)))
        XCTAssertEqual(refusal("/v1/open", "390"), .rateLimited(until: now.addingTimeInterval(390)))
        XCTAssertTrue(SyncStore.storeUnavailable(failure))
        for delay in [nil, "0", "-1", "1.5", "1e300", "999999999999999"] {
            XCTAssertEqual(refusal("/v1/records", delay), .rateLimited(until: nil))
        }
        XCTAssertEqual(refusal("/api/v2/auth/app-codes/redeem", "30"), .server(429))
        XCTAssertEqual(SyncTransport.serverFailure(path: "/v1/records/id/rekey", status: 429,
            bytes: Data(#"{"error":{"code":"limit_reached"}}"#.utf8), retryAfter: "60"), .server(429))
        fixture.activationError = failure
        let model = try fixture.make()
        await model.enroll()
        fixture.activationError = nil
        await model.retryActivation()
        XCTAssertEqual(model.step, .resolving)
        XCTAssertEqual(model.activationFailure, failure)
        XCTAssertEqual(fixture.calls, ["join:a", "enable"])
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

    func testExistingLocalListCanActivateAfterReviewWithNoNewLogins() async throws {
        let fixture = try Fixture(["a"])
        let initial = try fixture.make()
        _ = try fixture.add(XCTUnwrap(initial.plan?.selected.first))
        let model = Coordinator(entry: .existingAccounts, store: fixture.store, enableSync: { _ in try fixture.enable() })
        try model.prepare(accounts: [], servers: [], activeID: nil)
        XCTAssertTrue(model.canSubmit)
        await model.enroll()
        XCTAssertEqual(model.step, .backup)
        XCTAssertTrue(fixture.store.enabled)
    }

    func testAnUnreviewedLocalMembershipCannotRideAlongDuringActivation() async throws {
        let fixture = try Fixture(["a", "b"])
        let model = try fixture.make()
        model.select("b", included: false)
        // A different window adds the excluded account while the setup offer is open.
        _ = try fixture.add(XCTUnwrap(model.plan?.rows.first { $0.id == "b" }))
        await model.enroll()
        XCTAssertEqual(model.activationFailure, .changed)
        XCTAssertFalse(fixture.store.enabled)
        XCTAssertEqual(fixture.calls, ["join:a"])
    }

    func testRenewalRejectsDeploymentAndRecordChanges() async throws {
        let fixture = try Fixture(["a"], enabled: true)
        fixture.failures["a"] = .renewSignIn
        let first = try fixture.make(.addAccount(.init(fixture.logins[0])))
        await first.enroll()
        let request = try XCTUnwrap(first.resume(for: XCTUnwrap(first.trackedRows.first)))
        var current = fixture.logins[0]
        current.epoch = UUID()
        let renewed = try XCTUnwrap(request.renewed(with: current))
        let resumed = Coordinator(entry: .resume(renewed), store: fixture.store, base: renewed.base)
        var servers = fixture.servers
        servers[0].verifiedServerId = "replacement"
        XCTAssertThrowsError(try resumed.prepare(accounts: [current], servers: servers, activeID: current.id))
        try fixture.store.save(.fresh())
        XCTAssertThrowsError(try resumed.prepare(accounts: [current], servers: fixture.servers, activeID: current.id))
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
            enableSync: { _ in try fixture.enable() })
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
        XCTAssertNil(fixture.store.vault?.enrollmentIssues?["b"])
        XCTAssertEqual(model.step, .backup)
    }
}
#endif
