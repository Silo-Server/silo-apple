#if os(tvOS)
import SwiftUI

/// Gives the focus and every press to the standby screen of Silo Control, while
/// the page draws the same screen below it.
///
/// SwiftUI drops a player that is asked for while another cover comes up or
/// goes. So this one closes first when a player is due, and the players wait
/// for `isUp`. The screen on the page hides the page in between.
struct TVStandbyCover<Screen: View>: ViewModifier {
    /// The standby screen shows, and no player is due.
    let isWanted: Bool
    /// From when it is wanted until it is gone.
    @Binding var isUp: Bool
    @ViewBuilder let screen: () -> Screen

    func body(content: Content) -> some View {
        content
            // It can be wanted again by the time it has closed.
            .tvFocusCover(isPresented: isWanted, givesWay: true, onDismiss: { isUp = isWanted }, content: screen)
            .onChange(of: isWanted, initial: true) { _, isWanted in
                if isWanted { isUp = true }
            }
    }
}
#endif
