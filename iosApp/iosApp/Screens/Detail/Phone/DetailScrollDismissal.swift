import SwiftUI

#if os(iOS)
/// Pure dismissal threshold geometry shared with `DetailSwipeBack` (used by
/// the full-screen TV remote cover).
enum DetailDismissalPolicy {
    static func isAtTop(offset: CGFloat, topInset: CGFloat) -> Bool {
        // Include the top rubber-band region; do not wait for it to settle.
        offset + topInset <= 1
    }

    static func canBeginBack(isAtTop: Bool, velocity: CGPoint) -> Bool {
        isAtTop && velocity.y > 0 && abs(velocity.x) < velocity.y * 0.6
    }
}
#endif
