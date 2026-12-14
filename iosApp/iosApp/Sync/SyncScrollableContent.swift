#if !os(tvOS)
import SwiftUI

extension View {
    /// Keep the centered presentation when it fits. On a short sheet or
    /// with large text, the entire prompt and its actions scroll together.
    func syncScrollIfNeeded() -> some View {
        ViewThatFits(in: .vertical) {
            fixedSize(horizontal: false, vertical: true)
            ScrollView {
                fixedSize(horizontal: false, vertical: true)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}
#endif
