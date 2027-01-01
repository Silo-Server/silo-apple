#if os(iOS)
import UIKit

extension UIWindowScene {
    /// The page or sheet in front, which can present another one. A sheet that
    /// is closing doesn't count.
    var topViewController: UIViewController? {
        guard var top = keyWindow?.rootViewController else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
#endif
