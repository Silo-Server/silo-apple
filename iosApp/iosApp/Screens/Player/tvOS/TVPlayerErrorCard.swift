#if os(tvOS)
import SwiftUI

/// The playback error screen on Apple TV: a centered card with the player's
/// pill buttons. Retry takes focus when it is offered and does nothing but
/// play again, otherwise Go Back (``initialFocus(offersRetry:retryChangesASetting:)``).
/// Movement between the two is native focus; Menu stays with the player
/// shell's `onExitCommand`.
struct TVPlayerErrorCard: View {
    let message: String
    /// The Retry pill's title, or nil when retrying cannot help.
    let retryTitle: String?
    /// The Retry pill changes a setting before it plays again, as Switch to
    /// Automatic does on a Direct only device.
    var retryChangesASetting = false
    let onRetry: () -> Void
    let onGoBack: () -> Void

    enum FocusTarget: Hashable {
        case retry
        case goBack
    }

    @FocusState private var focusedTarget: FocusTarget?
    @Namespace private var focusNamespace
    @Environment(\.scenePhase) private var scenePhase

    /// Where focus starts. The card can appear under a press meant for the
    /// title that was loading, so the first focus is a button that changes
    /// nothing a viewer chose: Retry when all it does is play again, and Go
    /// Back when Retry would change a setting or is not offered.
    static func initialFocus(offersRetry: Bool, retryChangesASetting: Bool) -> FocusTarget {
        offersRetry && !retryChangesASetting ? .retry : .goBack
    }

    private var initialFocusTarget: FocusTarget {
        Self.initialFocus(offersRetry: retryTitle != nil, retryChangesASetting: retryChangesASetting)
    }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 52, weight: .semibold))
                .foregroundStyle(Color.siloWarning)
                .accessibilityHidden(true)
                .layoutPriority(1)

            Text(.playerErrorCantPlayTitle)
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .layoutPriority(1)

            // Server and engine messages arrive as written and can run long.
            // The message takes whatever height the screen leaves, and only
            // past that does it give way, so the pills always stay on screen.
            Text(message)
                .font(.siloBody)
                .foregroundStyle(.white.opacity(0.65))
                .multilineTextAlignment(.center)

            HStack(spacing: 24) {
                if let retryTitle {
                    Button(action: onRetry) {
                        pillLabel(Text(retryTitle), systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(TVPillButtonStyle(kind: .secondary))
                    .focused($focusedTarget, equals: .retry)
                    .prefersDefaultFocus(initialFocusTarget == .retry, in: focusNamespace)
                }

                Button(action: onGoBack) {
                    pillLabel(Text(.playerGoBack), systemImage: "chevron.backward")
                }
                .buttonStyle(TVPillButtonStyle(kind: .secondary))
                .focused($focusedTarget, equals: .goBack)
                .prefersDefaultFocus(initialFocusTarget == .goBack, in: focusNamespace)
            }
            .padding(.top, 18)
            .focusScope(focusNamespace)
            .layoutPriority(1)
        }
        .padding(.horizontal, 64)
        .padding(.vertical, 52)
        .frame(width: 960)
        .tvPlayerGlassPanel()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Nothing else on screen is focusable, and the card mounts in place
        // of the view that held focus, so seed it on every appearance: a
        // Retry that fails again mounts a new card.
        .onAppear {
            Task { @MainActor in
                await Task.yield()
                focusedTarget = initialFocusTarget
            }
        }
        // A Watch Party player stays open through TV sleep, which drops
        // focus, and the card does not reappear to seed it again. With
        // nothing focused, Menu cannot reach the player shell either.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            // A turn later, once focus has reattached to the scene.
            DispatchQueue.main.async {
                if focusedTarget == nil { focusedTarget = initialFocusTarget }
            }
        }
    }

    private func pillLabel(_ title: Text, systemImage: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: systemImage)
                .font(.system(size: 25, weight: .semibold))
            title
                .font(.system(size: 26, weight: .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        // Grows for longer translations.
        .frame(minWidth: 120)
    }
}
#endif
