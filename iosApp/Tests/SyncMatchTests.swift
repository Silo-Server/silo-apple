#if !os(tvOS)
import XCTest
import CryptoKit
@testable import Silo

@MainActor
final class SyncMatchTests: XCTestCase {
    private func login(_ user: String, on server: String = "studio") -> Account {
        Account(serverId: server, origin: "https://\(server).example.org", serverUserId: user,
                username: "Sam", accessToken: "synthetic", refreshToken: nil, epoch: UUID())
    }

    private func vault(_ logins: [Account]) throws -> SyncVault {
        var state = try SyncVault.fresh()
        let remote = try SyncVault.Remote(store: "https://sync.example.org", record: .syncRandom(16),
            token: .syncRandom(), wrappingKey: P256.KeyAgreement.PrivateKey().rawRepresentation,
            listKey: .syncRandom(), epoch: 1, version: 4)
        var list = try state.list
        list["devices"] = [try remote.device(state.id)]
        list["servers"] = logins.map { login -> SyncJSON in
            let id = login.serverUserId!
            return ["server_id": login.serverId, "addresses": [["url": login.origin]],
                    "accounts": [["account_id": id, "name": "Sam"]]]
        }
        try state.adopt(list, remote: remote)
        state.sessionEpochs = Dictionary(uniqueKeysWithValues: logins.map {
            ("\($0.serverId)/\($0.serverUserId!)", $0.epoch!)
        })
        return state
    }

    func testOnlyNewPersonalLoginsOfferEnrollmentOnceAnAdultProfileOpens() throws {
        var local = login("sam")
        let selection = try XCTUnwrap(SyncLoginOffer.candidate(local, previous: []))
        XCTAssertNil(SyncLoginOffer.candidate(local, previous: [local.id]))
        XCTAssertNil(SyncLoginOffer.candidate(local, previous: nil))
        let store = SyncStore(vault: try vault([]), persist: { _ in })
        func offer(_ child: Bool?) -> SyncLoginOffer? {
            SyncLoginOffer.review(selection, current: local, child: child, store: store,
                                  canCreate: true, server: local.serverId)
        }
        XCTAssertEqual(offer(false)?.identity.username, "Sam")
        XCTAssertEqual(offer(false)?.identity.server, "https://studio.example.org")
        XCTAssertNil(offer(true))
        XCTAssertNil(offer(nil))
        try store.save(vault([local]))
        XCTAssertNil(offer(false))
        try store.save(.fresh())
        XCTAssertEqual(offer(false)?.enabled, false)
        local.epoch = UUID()
        XCTAssertNil(offer(false))
        local.tvOwner = .init(pairing: "shared", server: "studio", account: "sam", join: "old")
        XCTAssertNil(SyncLoginOffer.candidate(local, previous: []))
    }

    func testPlaybackDefersOnlyAnEligibleOfferUntilPresentationResumes() throws {
        let router = AppRouter()
        let login = login("sam")
        let candidate = SyncLoginSelection(login)
        let choice = SyncLoginOffer(selection: candidate, identity: .init(login: login), enabled: true)
        router.syncLoginCandidate = candidate
        #if os(iOS)
        router.isRemotePlaybackEngaged = { true }
        XCTAssertTrue(router.syncOfferDeferred)
        XCTAssertNil(router.consumeSyncOffer(candidate, choice: choice))
        XCTAssertEqual(router.syncLoginCandidate, candidate)
        router.isRemotePlaybackEngaged = { false }
        #endif
        XCTAssertFalse(router.syncOfferDeferred)
        XCTAssertEqual(router.consumeSyncOffer(candidate, choice: choice)?.selection, candidate)
        XCTAssertNil(router.consumeSyncOffer(candidate, choice: choice))
        router.syncLoginCandidate = candidate
        router.isReceivingCompanionSetup = true
        XCTAssertNil(router.consumeSyncOffer(candidate, choice: nil))
        XCTAssertNil(router.syncLoginCandidate)
    }

    func testReviewKeepsAccountNamesAndServerAddressesSeparate() throws {
        let sam = login("a")
        var other = login("b", on: "lake")
        other.username = "Alex · Family"
        let state = try vault([sam])
        let review = try SyncDeviceMatch(state: state, saved: [sam, other]) { $0.serverId }
        let extra = try XCTUnwrap(review.remove.first?.identity)
        XCTAssertEqual(extra.username, "Alex · Family")
        XCTAssertEqual(extra.server, "https://lake.example.org")
        XCTAssertEqual(extra.description, "Alex · Family · https://lake.example.org")
        other.username = nil
        XCTAssertEqual(SyncAccountLabel(login: other).username, "b")
    }

    func testReviewIncludesOnlyExtraPersonalSessionsAndBindsBothSides() throws {
        let sam = login("a")
        let other = login("a", on: "lake")
        var shared = login("b")
        shared.tvOwner = .init(pairing: "shared", server: "studio", account: "b", join: "old")
        var state = try vault([sam])
        func review(_ logins: [Account]) throws -> SyncDeviceMatch {
            try SyncDeviceMatch(state: state, saved: logins) { $0.serverId }
        }
        let plan = try review([sam, shared, other])
        XCTAssertTrue(plan.canRemove)
        XCTAssertEqual(plan.keep.map(\.id), [sam.id])
        XCTAssertEqual(plan.remove.map(\.id), [other.id])
        XCTAssertTrue(try review([shared, sam]).matched)
        var pairedSam = sam
        pairedSam.tvOwner = .init(pairing: "shared", server: "studio", account: "a", join: "old")
        let conflict = try review([pairedSam, other])
        XCTAssertTrue(conflict.blocked)
        XCTAssertFalse(conflict.canRemove)
        XCTAssertFalse(conflict.matched)
        var replacement = other
        replacement.epoch = UUID()
        XCTAssertNotEqual(try review([sam, shared, replacement]), plan)
        state.remote?.version += 1
        XCTAssertNotEqual(try review([sam, shared, other]), plan)
        state.publication = .ordinary
        XCTAssertThrowsError(try review([sam, other]))
    }

    func testExtraPersonalLoginCannotBeRemovedAlongsideTheSamePairedUser() throws {
        let kept = login("sam")
        let extra = login("alex", on: "lake")
        let state = try vault([kept])
        var paired = login("alex", on: "mirror")
        paired.tvOwner = .init(pairing: "shared", server: "mirror", account: "alex", join: "original")
        let saved = [kept, extra, paired]
        let alias = try SyncDeviceMatch(state: state, saved: saved) { $0.serverId == "mirror" ? "lake" : $0.serverId }
        XCTAssertTrue(alias.blocked)
        XCTAssertFalse(alias.canRemove)
        let distinct = try SyncDeviceMatch(state: state, saved: saved) { $0.serverId }
        XCTAssertTrue(distinct.canRemove)
        var sameAddress = Account(serverId: "mirror", origin: extra.origin, serverUserId: "alex",
                                  accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        sameAddress.tvOwner = paired.tvOwner
        let address = try SyncDeviceMatch(state: state, saved: [kept, extra, sameAddress]) {
            $0.serverId == "mirror" ? nil : $0.serverId
        }
        XCTAssertTrue(address.blocked)
        XCTAssertFalse(address.canRemove)
    }

    func testEmptyListUnknownIdentityAndMissingOrReplacedLoginCannotRemove() throws {
        let sam = login("a")
        let extra = login("b")
        var state = try vault([])
        func review(_ saved: [Account]) throws -> SyncDeviceMatch {
            try SyncDeviceMatch(state: state, saved: saved) { $0.serverId }
        }
        XCTAssertFalse(try review([extra]).canRemove)
        state = try vault([sam])
        XCTAssertFalse(try review([extra]).canRemove)
        var changed = sam
        changed.epoch = UUID()
        XCTAssertFalse(try review([changed, extra]).canRemove)
        var unknown = extra
        unknown.serverUserId = nil
        XCTAssertFalse(try review([sam, unknown]).canRemove)
        state.unverified = ["studio/a": SyncMerge.earliest]
        XCTAssertFalse(try review([sam, extra]).canRemove)
    }

    func testUnexpectedEmptyResponseCannotAuthorizeRemoval() async throws {
        let store = SyncStore(vault: try vault([login("a")]), persist: { _ in })
        store.recordRequest = { _, _, _, _ in [:] }
        do {
            _ = try await store.readDeviceMatch()
            XCTFail("Used cached accounts after an empty response")
        } catch SyncFailure.changed {}
    }

    func testOfflineReviewCannotFallBackToCachedList() async throws {
        let store = SyncStore(vault: try vault([login("a")]), persist: { _ in })
        store.recordRequest = { _, method, headers, _ in
            XCTAssertEqual(method, "GET")
            XCTAssertNil(headers["If-None-Match"])
            throw URLError(.notConnectedToInternet)
        }
        do {
            _ = try await store.readDeviceMatch()
            XCTFail("Reviewed without a live read")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        }
    }
}
#endif
