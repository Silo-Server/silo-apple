#if os(iOS)
import SwiftUI
import UIKit

/// Presentation-mode decisions for `AudioFullPlayerView`.
///
/// Covers the full window across every iPhone Duo pose (folded cover screen
/// with a side status column, unfolded portrait `regular × regular`, unfolded
/// landscape, Book, Tabletop, and Tent) and on iPad (both portrait and
/// landscape) so the ambient canvas fills the display and rotating or folding
/// keeps one continuous presentation. Standard non-Duo iPhones remain a native
/// pull-down `.sheet`.
enum AudioPlayerPresentation {
    static func coversWindow(
        isPhoneIdiom: Bool,
        presentsDetailFullWindow: Bool,
        hasStatusColumn: Bool,
        horizontalSizeClass: UserInterfaceSizeClass?,
        verticalSizeClass: UserInterfaceSizeClass?
    ) -> Bool {
        if !isPhoneIdiom { return true }
        if presentsDetailFullWindow || hasStatusColumn { return true }
        return horizontalSizeClass == .regular && verticalSizeClass == .regular
    }

    /// Latches the active presentation mode while the full player is visible so
    /// a transient trait or geometry frame during folding/rotation cannot tear
    /// down one presentation to mount the other.
    static func effectiveCoversWindow(
        isPresented: Bool,
        liveCoversWindow: Bool,
        latchedCoversWindow: Bool?
    ) -> Bool {
        if isPresented, let latchedCoversWindow {
            return latchedCoversWindow
        }
        return liveCoversWindow
    }

    /// Guards sheet/fullScreenCover dismissal callbacks against stale bindings
    /// from a retired presentation style after another presentation took over.
    static func shouldDismiss(
        forCoversWindow presenterCoversWindow: Bool,
        currentCoversWindow: Bool,
        capturedToken: UUID,
        currentToken: UUID,
        isTopmostHost: Bool
    ) -> Bool {
        presenterCoversWindow == currentCoversWindow
            && capturedToken == currentToken
            && isTopmostHost
    }
}

/// Presents the full audiobook player from whichever surface is on top: the
/// open item-detail sheet, or the tab root when no detail is showing. Attach
/// it to both. Presenting from the root while a detail sheet is up made
/// SwiftUI dismiss the detail first and re-present it afterwards.
struct AudioPlayerPresentationModifier: ViewModifier {
    let router: AppRouter
    /// The detail sheet this modifier is attached to; nil for the tab root.
    var detailPresentationID: UUID? = nil

    @Environment(AudioPlaybackStore.self) private var audioStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var statusColumn: StatusColumnLayout?
    @State private var latchedCoversWindow: Bool?
    @State private var presentationToken = UUID()

    private var isTopmostHost: Bool {
        router.presentedItemDetail?.id == detailPresentationID
    }

    private var isPresented: Bool {
        audioStore.isShowingFullPlayer && isTopmostHost
    }

    private var liveCoversWindow: Bool {
        AudioPlayerPresentation.coversWindow(
            isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone && !ProcessInfo.processInfo.isiOSAppOnMac,
            presentsDetailFullWindow: router.presentsItemDetailFullWindow,
            hasStatusColumn: statusColumn != nil,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass
        )
    }

    private var effectiveCoversWindow: Bool {
        AudioPlayerPresentation.effectiveCoversWindow(
            isPresented: isPresented,
            liveCoversWindow: liveCoversWindow,
            latchedCoversWindow: latchedCoversWindow
        )
    }

    func body(content: Content) -> some View {
        let covers = effectiveCoversWindow
        let activeToken = presentationToken
        content
            .onGeometryChange(for: StatusColumnLayout?.self) { proxy in
                StatusColumnLayout(safeArea: proxy.safeAreaInsets)
            } action: { column in
                if column != statusColumn {
                    statusColumn = column
                }
            }
            .onChange(of: isPresented, initial: true) { _, presented in
                if presented {
                    if latchedCoversWindow == nil {
                        latchedCoversWindow = liveCoversWindow
                        presentationToken = UUID()
                    }
                } else {
                    latchedCoversWindow = nil
                    presentationToken = UUID()
                }
            }
            .sheet(isPresented: Binding(
                get: { isPresented && !covers },
                set: { newValue in
                    if !newValue,
                       AudioPlayerPresentation.shouldDismiss(
                           forCoversWindow: false,
                           currentCoversWindow: effectiveCoversWindow,
                           capturedToken: activeToken,
                           currentToken: presentationToken,
                           isTopmostHost: isTopmostHost
                       ) {
                        audioStore.dismissFullPlayer()
                    }
                }
            ), onDismiss: {
                // Defer detail refit until no full player presentation owns the window.
                if !audioStore.isShowingFullPlayer {
                    router.refitItemDetail()
                }
            }) {
                AudioFullPlayerView()
                    // The iPad app on a Mac doesn't pass the store into this
                    // sheet, even from a detail that has it, and the player
                    // traps reading it as it appears.
                    .environment(audioStore)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
            .fullScreenCover(isPresented: Binding(
                get: { isPresented && covers },
                set: { newValue in
                    if !newValue,
                       AudioPlayerPresentation.shouldDismiss(
                           forCoversWindow: true,
                           currentCoversWindow: effectiveCoversWindow,
                           capturedToken: activeToken,
                           currentToken: presentationToken,
                           isTopmostHost: isTopmostHost
                       ) {
                        audioStore.dismissFullPlayer()
                    }
                }
            ), onDismiss: {
                if !audioStore.isShowingFullPlayer {
                    router.refitItemDetail()
                }
            }) {
                AudioFullPlayerView()
                    .environment(audioStore)
                    .presentationBackground(.clear)
                    .audioPlayerPullDownDismiss {
                        audioStore.dismissFullPlayer()
                    }
            }
    }
}

// MARK: - Interactive pull-down dismissal for full-window player cover

private extension View {
    /// Lets a full-window audio player cover pull down to minimize into the
    /// mini player without interfering with horizontal scrubber drags or
    /// scrolled chapter lists.
    func audioPlayerPullDownDismiss(onDismiss: @escaping () -> Void) -> some View {
        background(AudioPlayerPullDownDismissInstaller(onDismiss: onDismiss))
    }
}

private struct AudioPlayerPullDownDismissInstaller: UIViewRepresentable {
    let onDismiss: () -> Void

    func makeCoordinator() -> AudioPlayerPullDownDismissCoordinator {
        AudioPlayerPullDownDismissCoordinator()
    }

    func makeUIView(context: Context) -> InstallerView {
        context.coordinator.onDismiss = onDismiss
        let view = InstallerView()
        view.coordinator = context.coordinator
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: InstallerView, context: Context) {
        context.coordinator.onDismiss = onDismiss
        if view.window != nil {
            context.coordinator.install(from: view)
        }
    }

    final class InstallerView: UIView {
        weak var coordinator: AudioPlayerPullDownDismissCoordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            coordinator?.install(from: self)
        }
    }
}

private final class AudioPlayerPullDownDismissCoordinator: NSObject, UIGestureRecognizerDelegate {
    var onDismiss: () -> Void = {}

    private weak var card: UIView?
    private weak var presented: UIViewController?
    private var cardBackground: UIColor?
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan))

    func install(from view: UIView) {
        guard card == nil else { return }
        var responder: UIResponder? = view
        var nearestVC: UIViewController?
        while let current = responder {
            if let vc = current as? UIViewController {
                nearestVC = vc
                break
            }
            responder = current.next
        }
        guard var controller = nearestVC else { return }
        while let parent = controller.parent { controller = parent }
        guard controller.presentingViewController != nil,
              controller.sheetPresentationController == nil,
              let card = controller.presentationController?.presentedView ?? controller.view else { return }
        self.card = card
        self.presented = controller
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        card.addGestureRecognizer(pan)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan, let card,
              presented?.presentedViewController == nil else { return false }
        let velocity = pan.velocity(in: card.superview)
        // Strictly vertical downward drags only so horizontal scrubber drags
        // are never intercepted.
        guard velocity.y > 0, abs(velocity.x) < velocity.y * 0.6 else { return false }
        let location = pan.location(in: card)
        // Never intercept gestures inside the iPhone Duo side status / vertical
        // toolbar column so touching or scrubbing the side menu never drags
        // the player page.
        if isInsideSideToolbarColumn(location: location, in: card) {
            return false
        }
        return !startsOnInteractiveChromeOrScrollableContent(at: location, in: card)
    }

    private func isInsideSideToolbarColumn(location: CGPoint, in card: UIView) -> Bool {
        let insets = card.safeAreaInsets
        if insets.right >= StatusColumnLayout.minimumWidth,
           location.x >= card.bounds.width - insets.right - 8 {
            return true
        }
        if insets.left >= StatusColumnLayout.minimumWidth,
           location.x <= insets.left + 8 {
            return true
        }
        return false
    }

    private func startsOnInteractiveChromeOrScrollableContent(at location: CGPoint, in card: UIView) -> Bool {
        var view = card.hitTest(location, with: nil)
        while let current = view, current !== card {
            if current is UINavigationBar || current is UIToolbar || current is UIControl {
                return true
            }
            if let scrollView = current as? UIScrollView,
               scrollView.contentSize.height > scrollView.bounds.height + 1 {
                return true
            }
            view = current.superview
        }
        return false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let card else { return }
        let translation = max(0, recognizer.translation(in: card.superview).y)
        let velocity = recognizer.velocity(in: card.superview).y
        let height = max(card.bounds.height, 1)

        switch recognizer.state {
        case .began:
            if cardBackground == nil { cardBackground = card.backgroundColor }
            card.backgroundColor = .clear
            setCornerRadius(card, radius: 28)
        case .changed:
            card.transform = CGAffineTransform(translationX: 0, y: translation)
        case .ended:
            if translation >= min(height * 0.22, 140) || (translation >= 35 && velocity >= 800) {
                let remaining = max(height - translation, 1)
                let duration = min(max(TimeInterval(remaining / max(velocity, 1)), 0.12), 0.24)
                UIView.animate(withDuration: duration, delay: 0, options: .curveEaseOut) {
                    card.transform = CGAffineTransform(translationX: 0, y: height)
                } completion: { _ in
                    card.alpha = 0
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction, self.onDismiss)
                }
            } else {
                springBack(card)
            }
        case .cancelled, .failed:
            springBack(card)
        default:
            break
        }
    }

    private func springBack(_ card: UIView) {
        UIView.animate(withDuration: 0.34, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0) {
            card.transform = .identity
        } completion: { _ in
            guard self.pan.state == .possible else { return }
            self.setCornerRadius(card, radius: 0)
            if let background = self.cardBackground {
                card.backgroundColor = background
                self.cardBackground = nil
            }
        }
    }

    private func setCornerRadius(_ card: UIView, radius: CGFloat) {
        card.layer.cornerRadius = radius
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = radius > 0
    }
}
#endif
