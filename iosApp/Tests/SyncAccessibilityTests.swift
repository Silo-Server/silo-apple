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
}
#endif
