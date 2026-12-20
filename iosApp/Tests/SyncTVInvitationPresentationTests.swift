#if os(tvOS)
import Foundation
import XCTest
@testable import Silo

final class SyncTVInvitationPresentationTests: XCTestCase {
    private func makeOffer(fingerprint: String, server: String = "Home", account: String = "alex") throws -> SyncTVSlot.Offer {
        let scope = try SyncTVSlot.Scope([
            "serverId": server.lowercased(),
            "accountId": account,
            "joinId": "2026-12-15T12:00:00.000Z"
        ])
        return SyncTVSlot.Offer(
            scope: scope,
            position: 1,
            name: server,
            endpoint: "https://\(server.lowercased()).example.org",
            code: "CODE1234",
            fingerprint: fingerprint,
            expiry: Date().addingTimeInterval(600),
            accountName: account
        )
    }

    private func makeSlot(
        id: String,
        closed: Bool? = nil,
        offers: [SyncTVSlot.Offer] = [],
        withSession: Bool = false
    ) throws -> SyncTVSlot {
        let scope = try SyncTVSlot.Scope([
            "serverId": "home",
            "accountId": "alex",
            "joinId": "2026-12-15T12:00:00.000Z"
        ])
        let sessions = withSession
            ? [SyncTVSlot.Saved(scope: scope, server: "local-home", account: "local-alex", epoch: UUID())]
            : []
        var slot = try SyncTVSlot(
            id: id,
            store: "https://sync.example.org",
            inbox: .syncRandom(),
            key: .syncRandom(),
            token: .syncRandom(),
            sessions: sessions,
            secrets: [:]
        )
        slot.offers = offers
        slot.closed = closed
        return slot
    }

    func testInvitationsSkipClosedSlotsAndKeepDistinctIDsAcrossSlots() throws {
        let sharedFingerprint = "fp-same"
        let openA = try makeSlot(id: "slot-a", offers: [try makeOffer(fingerprint: sharedFingerprint, server: "Home")])
        let openB = try makeSlot(id: "slot-b", offers: [try makeOffer(fingerprint: sharedFingerprint, server: "Studio")])
        let closed = try makeSlot(id: "slot-closed", closed: true, offers: [try makeOffer(fingerprint: "fp-closed")])

        let items = SyncTVSyncStatus.invitations(from: [openA, closed, openB])
        XCTAssertEqual(items.map(\.id), ["slot-a/fp-same", "slot-b/fp-same"])
        XCTAssertEqual(Set(items.map(\.id)).count, 2)
    }

    func testLivePairingRequiresOpenSlotWithActiveSessions() throws {
        let closedWithSession = try makeSlot(id: "closed", closed: true, withSession: true)
        let openEmpty = try makeSlot(id: "empty", withSession: false)
        let openLive = try makeSlot(id: "live", withSession: true)

        XCTAssertFalse(SyncTVSyncStatus.hasLivePairing(in: []))
        XCTAssertFalse(SyncTVSyncStatus.hasLivePairing(in: [closedWithSession, openEmpty]))
        XCTAssertTrue(SyncTVSyncStatus.hasLivePairing(in: [closedWithSession, openLive]))
    }

    func testSettingsValuePrioritizesPendingInvitationsOverPairedAndUnpaired() throws {
        let unpaired = try makeSlot(id: "empty", withSession: false)
        let paired = try makeSlot(id: "paired", withSession: true)
        let closed = try makeSlot(id: "closed", closed: true, withSession: true)
        let withOffer = try makeSlot(id: "offer", offers: [try makeOffer(fingerprint: "fp-1")], withSession: true)

        XCTAssertEqual(
            AppLanguage.inEnglish { AppLanguage.string(SyncTVSyncStatus.settingsValue(slots: [unpaired])) },
            AppLanguage.inEnglish { AppLanguage.string(.settingsGeneralNotPaired) }
        )
        XCTAssertEqual(
            AppLanguage.inEnglish { AppLanguage.string(SyncTVSyncStatus.settingsValue(slots: [paired])) },
            AppLanguage.inEnglish { AppLanguage.string(.siloSyncTvConnected) }
        )
        XCTAssertEqual(
            AppLanguage.inEnglish { AppLanguage.string(SyncTVSyncStatus.settingsValue(slots: [closed])) },
            AppLanguage.inEnglish { AppLanguage.string(.siloSyncTvInvitationsUnavailable) }
        )
        XCTAssertEqual(
            AppLanguage.inEnglish { AppLanguage.string(SyncTVSyncStatus.settingsValue(slots: [paired], refreshFailed: true)) },
            AppLanguage.inEnglish { AppLanguage.string(.siloSyncTvInvitationsUnavailable) }
        )
        XCTAssertEqual(
            AppLanguage.inEnglish { AppLanguage.string(SyncTVSyncStatus.settingsValue(slots: [paired, withOffer])) },
            AppLanguage.inEnglish { AppLanguage.string(.siloSyncTvInvitations) }
        )
    }

    func testFallbackInvitationIDSelectsAdjacentSurvivorOrNilWhenEmpty() throws {
        let a = SyncTVInvitationItem(slotID: "s", offer: try makeOffer(fingerprint: "a"))
        let b = SyncTVInvitationItem(slotID: "s", offer: try makeOffer(fingerprint: "b"))
        let c = SyncTVInvitationItem(slotID: "s", offer: try makeOffer(fingerprint: "c"))

        XCTAssertEqual(
            SyncTVSyncStatus.fallbackInvitationID(afterRemoving: b.id, previous: [a, b, c], remaining: [a, c]),
            c.id
        )
        XCTAssertEqual(
            SyncTVSyncStatus.fallbackInvitationID(afterRemoving: c.id, previous: [a, b, c], remaining: [a, b]),
            b.id
        )
        XCTAssertNil(
            SyncTVSyncStatus.fallbackInvitationID(afterRemoving: a.id, previous: [a], remaining: [])
        )
        XCTAssertEqual(
            SyncTVSyncStatus.fallbackInvitationID(afterRemoving: a.id, previous: [a, b], remaining: [a, b]),
            a.id
        )
    }
}
#endif
