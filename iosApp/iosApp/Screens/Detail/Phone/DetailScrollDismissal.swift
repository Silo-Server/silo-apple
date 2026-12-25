import SwiftUI

#if os(iOS)
/// When a downward pull may close the page (`DetailSwipeBack`).
enum DetailDismissalPolicy {
    static func isAtTop(offset: CGFloat, topInset: CGFloat) -> Bool {
        // Include the top rubber-band region; do not wait for it to settle.
        offset + topInset <= 1
    }

    static func canBeginBack(velocity: CGPoint) -> Bool {
        velocity.y > 0 && abs(velocity.x) < velocity.y * 0.6
    }
}
#endif
