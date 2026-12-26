#if !os(tvOS)
import SwiftUI

/// Covers the app while it changes over to another profile. Closing a
/// profile resets what its cards draw at once, and the next Home paints its
/// saved rows and badges before the server answers for each, so uncovered
/// the two profiles' screens mix.
struct ProfileOpeningCoverModifier: ViewModifier {
    let router: AppRouter

    func body(content: Content) -> some View {
        content
            .accessibilityHidden(router.profileCover != nil)
            .overlay {
                ZStack {
                    if let cover = router.profileCover {
                        ProfileOpeningCover(profile: cover.profile)
                            .id(cover.id)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: AppRouter.profileCoverFade), value: router.profileCover?.id)
            }
    }
}

private struct ProfileOpeningCover: View {
    let profile: UserProfile
    @State private var showsProgress = false

    var body: some View {
        ZStack {
            MarqueeBackdrop()
            VStack(spacing: 28) {
                ProfileTile(profile: profile, size: 112) {}
                    .fixedSize()
                    .allowsHitTesting(false)
                    .accessibilityRemoveTraits(.isButton)
                ProgressView()
                    .tint(.siloOnSurface)
                    .opacity(showsProgress ? 1 : 0)
            }
        }
        .contentShape(.rect)
        .task {
            // Most switches finish before a spinner would help.
            try? await Task.sleep(for: .seconds(1))
            withAnimation { showsProgress = true }
        }
    }
}
#endif
