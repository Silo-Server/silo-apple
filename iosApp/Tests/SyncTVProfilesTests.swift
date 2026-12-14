import XCTest
@testable import Silo

final class SyncTVProfilesTests: XCTestCase {
    private let shared = UUID()
    private let now = Date()

    private func link(_ account: String, owner: String = "first", local: Bool = false,
                      pin: Bool = true, sharedID: UUID? = nil) throws -> SyncTVFace.Link {
        let scope = try SyncTVSlot.Scope(["serverId": "deployment", "accountId": account,
                                          "joinId": "2026-12-01T00:00:00.000Z"])
        let member = SyncTVMember(owner: owner, server: "server", account: account, epoch: UUID(),
                                  origin: "https://example.org", username: account, scope: scope)
        let profile = UserProfile(id: "local-" + account, name: "Taylor", avatarEmoji: nil, hasPin: pin, isChild: true)
        return SyncTVFace.Link(member: member, profile: profile, syncID: local ? nil : (sharedID ?? shared), updated: now)
    }

    func testOneFacePerPairingAndSharedIDOnly() throws {
        let rows = try [link("a", pin: false), link("b"), link("c"), link("d", owner: "second"),
                        link("e", local: true), link("f", local: true), link("g", sharedID: UUID())]
        let faces = SyncTVFace.grouped(rows)
        XCTAssertEqual(faces.count, 5)
        XCTAssertEqual(faces.last?.links.map(\.member.account), ["g"])
        XCTAssertEqual(faces[0].links.map(\.profile.id), ["local-a", "local-b", "local-c"])
        XCTAssertTrue(faces[0].tile.hasPin)
        XCTAssertEqual(faces[0].tile.name, "Taylor")
        XCTAssertEqual(faces[0].accountLabel, "a")
        XCTAssertEqual(faces[2].accountLabel, "e · example.org")
        XCTAssertEqual(Set(faces.map(\.id)).count, 5)
        let remaining = SyncTVFace.grouped(Array(rows.dropFirst()))
        XCTAssertEqual(remaining.first?.id, faces[0].id)
        XCTAssertEqual(remaining.first?.links.count, 2)
    }

    func testRemovedJoinAndManualSignInCannotInheritPairing() throws {
        let member = try link("a").member
        let saved = SyncTVSlot.Saved(scope: member.scope, server: member.server, account: member.account,
                                     epoch: member.epoch)
        var slot = SyncTVSlot(id: member.owner, store: "https://example.org", inbox: Data(), key: Data(),
                              token: Data(), sessions: [saved], secrets: [:])
        var row = Account(localAccountId: member.account, serverId: member.server, origin: member.origin,
                          serverUserId: member.scope.account, username: "  ", accessToken: "synthetic",
                          refreshToken: nil, epoch: member.epoch)
        XCTAssertEqual(SyncTVMember.members(slots: [slot], accounts: [row]), [member])
        XCTAssertEqual(SyncTVMember.members(slots: [], local: [member.owner: [saved]], accounts: [row]), [member])
        slot.removed = [member.scope]
        XCTAssertTrue(SyncTVMember.members(slots: [slot], accounts: [row]).isEmpty)
        slot.removed = []
        row.epoch = UUID()
        XCTAssertTrue(SyncTVMember.members(slots: [slot], accounts: [row]).isEmpty)
    }

    @MainActor
    func testLockAfterProfileCommitKeepsSuccessWithoutRestoringTheOldVisit() async throws {
        let selection = SyncTVFace.Selection(link: try link("a"), proof: "first")
        let attempt = PairedProfileAttempt()
        var installed: String?
        var remembered: String?
        let opened = try await selection.open(attempt: attempt) { choice, owner in
            XCTAssertTrue(owner.commit {
                installed = choice.link.profile.id
                return true
            })
            // The TV locks and another visit opens the same profile while cleanup awaits.
            owner.invalidate()
            let later = SyncTVFace.Selection(link: choice.link, proof: "later")
            _ = try await later.open(attempt: PairedProfileAttempt()) { newer, next in
                XCTAssertTrue(next.commit {
                    installed = newer.link.profile.id
                    return true
                })
            } onCurrent: {
                remembered = later.proof
            }
        } onCurrent: {
            remembered = selection.proof
        }
        XCTAssertEqual(opened.id, installed)
        XCTAssertEqual(remembered, "later")
    }

    @MainActor
    func testProfileActivationFailureCannotPublishProofs() async throws {
        let selection = SyncTVFace.Selection(link: try link("a"), proof: "first")
        let attempt = PairedProfileAttempt()
        do {
            _ = try await selection.open(attempt: attempt) { _, owner in
                owner.invalidate()
                guard owner.commit({ true }) else { throw SyncFailure.changed }
            } onCurrent: {
                XCTFail("A rejected selection must not publish proofs.")
            }
            XCTFail("The selection was invalidated before the write.")
        } catch SyncFailure.changed {}
    }

    @MainActor
    func testOneAttemptPerServerAndNoProofForOfflineRejectedOrChangedProfile() async throws {
        let face = try XCTUnwrap(SyncTVFace.grouped([link("a"), link("b"), link("c"), link("d")]).first)
        var calls = [String: Int]()
        let grants = try await face.authorize { row in
            let id = row.member.account
            calls[id, default: 0] += 1
            if id == "b" { throw ProfileTransitionError.incorrectPIN }
            if id == "c" { throw URLError(.notConnectedToInternet) }
            return "proof-" + id
        }
        XCTAssertEqual(calls, ["a": 1, "b": 1, "c": 1, "d": 1])
        XCTAssertEqual(grants.mapValues { $0.proof ?? "" }, ["a": "proof-a", "d": "proof-d"])
        let old = try XCTUnwrap(grants["d"]?.link)
        let changed = SyncTVFace.Link(member: old.member, profile: old.profile, syncID: old.syncID,
                                      updated: old.updated.addingTimeInterval(1))
        XCTAssertFalse(old.matches(changed))
        XCTAssertFalse(old.matches(.init(member: old.member, profile: old.profile, syncID: nil, updated: old.updated)))
        do {
            _ = try await face.authorize { $0.member.account == "a" ? nil : "other" }
            XCTFail("A peer's proof must never open the active protected profile.")
        } catch ProfileTransitionError.missingPINProof {}
    }
}
