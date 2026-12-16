#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

@MainActor
final class SyncAccessibilityTests: XCTestCase {
    func testAccountReviewCanScrollInAShortSheetAtLargeTextSizes() async throws {
        let store = SyncStore(vault: try .fresh(), persist: { _ in })
        for reason in [SyncAccountReview.Reason.uncertain, .reused] {
            let _: SyncAccountReview.Decision = await withCheckedContinuation { answer in
                defer { answer.resume(returning: .cancel) }
                let review = SyncAccountReview(id: UUID(), reason: reason,
                    label: "https://media.example.org\nJordan Jones → Jordan Smith", answer: answer)
                let sheet = SyncAccountReviewView(store: store, review: review)
                let compact = CGSize(width: 375, height: 290)
                let expanded = CGSize(width: compact.width, height: 900)
                let regular = UIHostingController(rootView: sheet.dynamicTypeSize(.large))
                XCTAssertLessThan(regular.sizeThatFits(in: expanded).height, expanded.height)

                let large = UIHostingController(rootView: sheet.dynamicTypeSize(.accessibility4))
                XCTAssertGreaterThan(large.sizeThatFits(in: expanded).height, compact.height)
                XCTAssertLessThanOrEqual(large.sizeThatFits(in: compact).height, compact.height + 1)
            }
        }
    }

    func testEnrollmentSheetAndBackupFormLayoutAtLargeTextSizes() throws {
        let store = SyncStore(vault: try .fresh(), persist: { _ in })
        let home = ServerEntry(id: "home", url: "https://home.example.org", fetchedName: "Home Studio",
                               lastUsedAt: Date(), verifiedServerId: "srv-home")
        let away = ServerEntry(id: "away", url: "https://away.example.org", fetchedName: "Friend Server",
                               lastUsedAt: Date(), verifiedServerId: "srv-away")
        let active = Account(localAccountId: "a1", serverId: home.id, origin: home.url, serverUserId: "u1",
                             username: "Alex", accessToken: "synthetic", refreshToken: nil, epoch: UUID())
        var expired = Account(localAccountId: "a2", serverId: away.id, origin: away.url, serverUserId: "u2",
                              username: "Jordan", accessToken: nil, refreshToken: nil, epoch: nil)
        expired.needsSignIn = true
        let coordinator = SyncEnrollmentCoordinator(entry: .existingAccounts, store: store)
        try coordinator.prepare(accounts: [active, expired], servers: [home, away], activeID: active.id)
        XCTAssertEqual(coordinator.step, .choosing)

        let compact = CGSize(width: 375, height: 340)
        let expanded = CGSize(width: 375, height: 1200)

        let enroll = SyncEnrollmentView(coordinator: coordinator)
            .dynamicTypeSize(.accessibility4)
        let enrollHost = UIHostingController(rootView: enroll)
        XCTAssertGreaterThan(enrollHost.sizeThatFits(in: expanded).height, compact.height)
        XCTAssertLessThanOrEqual(enrollHost.sizeThatFits(in: compact).height, compact.height + 1)

        let backup = Form {
            SyncBackupView(store: store, hasUnresolvedIssues: true, onDone: {})
        }
        .formStyle(.grouped)
        .dynamicTypeSize(.accessibility4)
        let backupHost = UIHostingController(rootView: backup)
        XCTAssertLessThanOrEqual(backupHost.sizeThatFits(in: compact).height, compact.height + 1)
    }

    func testRestoreViewRendersWithRouterInEnvironment() throws {
        let store = SyncStore(vault: try .fresh(), persist: { _ in })
        let router = AppRouter()
        let view = SyncRestoreView(store: store)
            .environment(router)
            .dynamicTypeSize(.accessibility4)
        let host = UIHostingController(rootView: view)
        let size = host.sizeThatFits(in: CGSize(width: 375, height: 600))
        XCTAssertGreaterThan(size.height, 0)
        XCTAssertLessThanOrEqual(size.height, 601)
    }
}
#endif
