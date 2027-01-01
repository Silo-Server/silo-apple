#if os(tvOS)
import SwiftUI

/// The full screen player of a library title, over whatever page is open.
struct TVLibraryPlayerPresentation<Player: View>: ViewModifier {
    let router: AppRouter
    /// Something else still stands where the player goes.
    let waits: Bool
    /// The channel of a phone's launch takes its place.
    var givesWay = false
    @Binding var isUp: Bool
    @ViewBuilder let player: (AppRouter.PlayerPresentation) -> Player
    /// What is up, which follows ``title``. A cover only goes by the animation
    /// of the change that it is from.
    @State private var shown: AppRouter.PlayerCover?

    private var title: AppRouter.PlayerPresentation? { waits ? nil : router.presentedPlayer }

    func body(content: Content) -> some View {
        content
            .fullScreenCover(item: Binding(
                get: { shown },
                set: {
                    shown = $0
                    router.presentedPlayer = $0?.presentation
                }
            ), onDismiss: { isUp = false }) { cover in
                player(cover.presentation)
                    .id(cover.presentation.id)
                    .onAppear { isUp = true }
            }
            .onChange(of: title, initial: true) { _, title in
                withTransaction(.forCover(atOnce: givesWay || title?.isPhoneLaunch == true)) {
                    shown = title.map(AppRouter.PlayerCover.init)
                }
            }
    }
}

extension Transaction {
    /// - Parameter atOnce: For a phone's launch, which Back has to end at any
    ///   moment: while a cover rises or leaves, tvOS drops every press of the
    ///   remote.
    static func forCover(atOnce: Bool) -> Transaction {
        var transaction = Transaction()
        transaction.disablesAnimations = atOnce
        return transaction
    }
}
#endif
