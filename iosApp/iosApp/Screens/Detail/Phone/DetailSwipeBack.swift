#if os(iOS)
import SwiftUI
import UIKit

/// Close finishes the card's swipe transition, or calls the standard
/// dismiss closure when the system owns the transition.
@MainActor
final class DetailSwipeBackController {
    fileprivate weak var coordinator: DetailSwipeBackCoordinator?
    fileprivate var fallbackDismiss: (() -> Void)?

    func dismiss() {
        if let coordinator {
            coordinator.dismissHorizontally()
        } else {
            fallbackDismiss?()
        }
    }
}

extension View {
    /// Swipe toward the trailing edge to go back from the detail card. Pages
    /// pushed inside the card use the system back swipe, which shows the
    /// previous page underneath. On the card's first page the whole card
    /// follows the finger and closes.
    ///
    /// A pull down anywhere on a title at its scroll origin also closes it.
    /// UIKit handles sheet dismissal and native zoom transitions.
    ///
    /// Apply to the card's root page, inside its navigation stack.
    func detailSwipeBack(
        _ mode: DetailSwipeBackMode,
        controller: DetailSwipeBackController? = nil,
        onDismiss: @escaping () -> Void
    ) -> some View {
        background(DetailSwipeBackInstaller(
            mode: mode,
            controller: controller,
            dismiss: onDismiss
        ))
    }
}

enum DetailSwipeBackMode: Equatable {
    case systemZoom
    case sideways
    case catalog(sourceID: UUID?)
    case remote

    static func detail(_ presentation: AppRouter.ItemDetailPresentation, usesSystemZoom: Bool) -> Self {
        if usesSystemZoom { return .systemZoom }
        // Requests use sheet dismissal and Explore All has pull-to-refresh.
        if presentation.request != nil || presentation.section != nil { return .sideways }
        return .catalog(sourceID: presentation.zoomSourceID)
    }

    var allowsVerticalPull: Bool {
        switch self {
        case .catalog, .remote: true
        case .systemZoom, .sideways: false
        }
    }
}

enum DetailSwipeBackAxis: Equatable {
    case horizontal
    case vertical
}

enum DetailSwipeBackPolicy {
    /// Decides whether a root-page drag should dismiss sideways or downward.
    static func beginAxis(
        velocity: CGPoint,
        direction: CGFloat,
        allowsVerticalPull: Bool
    ) -> DetailSwipeBackAxis? {
        if canBegin(velocity: velocity, direction: direction) {
            return .horizontal
        }
        if allowsVerticalPull, DetailDismissalPolicy.canBeginBack(isAtTop: true, velocity: velocity) {
            return .vertical
        }
        return nil
    }

    /// The same mostly-sideways test as the pull-down's mostly-downward one.
    static func canBegin(velocity: CGPoint, direction: CGFloat) -> Bool {
        let forward = velocity.x * direction
        return forward > 0 && abs(velocity.y) < forward * 0.6
    }

    static func shouldComplete(translation: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
        translation >= width * 0.35 || (translation >= 40 && velocity >= 800)
    }

    /// Scale around the initial contact so a pull from the bottom keeps the
    /// same point under the finger as one from the artwork.
    static func catalogTransform(
        translation: CGPoint, origin: CGPoint, bounds: CGRect, progress: CGFloat
    ) -> CGAffineTransform {
        let shrink = 0.28 * min(max(progress, 0), 1)
        return CGAffineTransform(
            translationX: translation.x + (origin.x - bounds.midX) * shrink,
            y: translation.y + (origin.y - bounds.midY) * shrink
        ).scaledBy(x: 1 - shrink, y: 1 - shrink)
    }

    static func shouldFinish(
        mode: DetailSwipeBackMode, axis: DetailSwipeBackAxis, distance: CGFloat, speed: CGFloat,
        origin: CGPoint, bounds: CGRect
    ) -> Bool {
        // A decisive reversal cancels even after crossing the distance threshold.
        if case .catalog = mode, speed < -300 { return false }
        switch axis {
        case .horizontal:
            return shouldComplete(translation: distance, velocity: speed, width: bounds.width)
        case .vertical:
            // Near the bottom, allow a deliberate pull through half the remaining
            // space, with a floor so a small adjustment never counts as a drag.
            if case .catalog = mode, distance >= max(56, (bounds.maxY - origin.y) / 2) {
                return true
            }
            return shouldCompleteVertical(translation: distance, velocity: speed, height: bounds.height)
        }
    }

    static func shouldCompleteVertical(translation: CGFloat, velocity: CGFloat, height: CGFloat) -> Bool {
        translation >= min(height * 0.25, 160) || (translation >= 35 && velocity >= 800)
    }
}

private struct DetailSwipeBackInstaller: UIViewRepresentable {
    let mode: DetailSwipeBackMode
    let controller: DetailSwipeBackController?
    let dismiss: () -> Void

    func makeCoordinator() -> DetailSwipeBackCoordinator {
        DetailSwipeBackCoordinator()
    }

    func makeUIView(context: Context) -> InstallerView {
        context.coordinator.mode = mode
        context.coordinator.dismiss = dismiss
        controller?.coordinator = context.coordinator
        controller?.fallbackDismiss = dismiss
        let view = InstallerView()
        view.coordinator = context.coordinator
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: InstallerView, context: Context) {
        context.coordinator.mode = mode
        context.coordinator.dismiss = dismiss
        controller?.coordinator = context.coordinator
        controller?.fallbackDismiss = dismiss
        if view.window != nil {
            context.coordinator.install(from: view)
        }
    }

    final class InstallerView: UIView {
        weak var coordinator: DetailSwipeBackCoordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            coordinator?.install(from: self)
        }
    }
}

final class DetailSwipeBackCoordinator: NSObject, UIGestureRecognizerDelegate {
    var mode: DetailSwipeBackMode = .systemZoom
    var dismiss: () -> Void = {}

    private weak var navigation: UINavigationController?
    private weak var card: UIView?
    private weak var presented: UIViewController?
    private var popDelegates: [PopGestureDelegate] = []
    private lazy var cardPan = UIPanGestureRecognizer(target: self, action: #selector(handleCardPan))
    private var cardBackground: UIColor?
    private var dragSnapshot: UIView?
    private var hiddenCardSubviews: [UIView] = []
    private var allowsVerticalPull = false
    private var roundsCardWhileDragging = false
    private var isDismissing = false
    private var touchOrigin = CGPoint.zero
    private var activeAxis: DetailSwipeBackAxis = .horizontal

    func install(from view: UIView) {
        guard let navigation = self.navigation ?? view.nearestNavigationController else { return }
        if self.navigation == nil {
            self.navigation = navigation

            // A hidden navigation bar turns the system back swipe off; the card's
            // pages draw their own Back button, so turn it back on.
            var recognizers = [navigation.interactivePopGestureRecognizer]
            if #available(iOS 26.0, *) {
                recognizers.append(navigation.interactiveContentPopGestureRecognizer)
            }
            for case let recognizer? in recognizers {
                let delegate = PopGestureDelegate(navigation: navigation, original: recognizer.delegate)
                recognizer.delegate = delegate
                recognizer.isEnabled = true
                popDelegates.append(delegate)
            }
        }

        var presented: UIViewController = navigation
        while let parent = presented.parent { presented = parent }
        // The system zoom transition already has its own interactive dismissal.
        guard mode != .systemZoom else { return }
        let isSheet = presented.sheetPresentationController != nil
        roundsCardWhileDragging = !isSheet
        allowsVerticalPull = !isSheet && mode.allowsVerticalPull
        guard self.card == nil else { return }
        guard presented.presentingViewController != nil,
              let card = presented.presentationController?.presentedView ?? presented.view else { return }
        self.card = card
        self.presented = presented
        cardPan.maximumNumberOfTouches = 1
        cardPan.delegate = self
        card.addGestureRecognizer(cardPan)
    }

    /// +1 when Back is a swipe to the right, -1 in right-to-left layouts.
    private var direction: CGFloat {
        card?.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
    }

    /// Programmatic dismiss (e.g. tapping the Close button).
    /// Slides a window-level snapshot while immediately dismissing SwiftUI
    /// underneath so live hosting views never transform or re-run safe-area /
    /// fold geometry observers mid-dismissal.
    @MainActor
    func dismissHorizontally() {
        guard !isDismissing else { return }
        guard let card, card.window != nil, !UIAccessibility.isReduceMotionEnabled else {
            dismiss()
            return
        }
        isDismissing = true
        // Let the navigation bar button finish handling the tap.
        DispatchQueue.main.async { [weak self, weak card] in
            guard let self else { return }
            guard let card else {
                self.dismissWithoutAnimation()
                return
            }
            self.prepareCardForDrag(card)
            self.slideAway(card, axis: .horizontal, velocityPoint: .zero)
        }
    }

    private func prepareCardForDrag(_ card: UIView) {
        if let existing = dragSnapshot {
            existing.layer.removeAllAnimations()
            return
        }
        // Transforming live hosting views invalidates safe areas and fold
        // geometry on every frame. Leave them alone if capture fails.
        guard let snapshot = card.snapshotView(afterScreenUpdates: false) else { return }
        snapshot.frame = card.bounds
        snapshot.isUserInteractionEnabled = false
        if roundsCardWhileDragging {
            snapshot.layer.cornerRadius = 28
            snapshot.layer.cornerCurve = .continuous
            snapshot.clipsToBounds = true
        }
        hiddenCardSubviews = card.subviews.filter { !$0.isHidden }
        hiddenCardSubviews.forEach { $0.isHidden = true }
        card.addSubview(snapshot)
        dragSnapshot = snapshot
        cardBackground = card.backgroundColor
        card.backgroundColor = .clear
    }

    @objc private func handleCardPan(_ pan: UIPanGestureRecognizer) {
        guard let card, !isDismissing else { return }
        let translationPoint = pan.translation(in: card.superview)
        let velocityPoint = pan.velocity(in: card.superview)
        let horizontal = activeAxis == .horizontal
        let distance = max(0, horizontal ? translationPoint.x * direction : translationPoint.y)
        switch pan.state {
        case .began:
            prepareCardForDrag(card)
            fallthrough
        case .changed:
            guard let dragSnapshot else { return }
            let extent = horizontal ? card.bounds.width : card.bounds.height
            let fraction = min(distance / max(extent, 1), 1)
            if case .catalog = mode, !UIAccessibility.isReduceMotionEnabled {
                dragSnapshot.transform = DetailSwipeBackPolicy.catalogTransform(
                    translation: distance > 0 ? translationPoint : .zero, origin: touchOrigin,
                    bounds: card.bounds, progress: fraction * 2
                )
            } else {
                dragSnapshot.transform = CGAffineTransform(
                    translationX: horizontal ? distance * direction : 0,
                    y: horizontal ? 0 : distance
                )
            }
            reveal(fraction)
        case .ended:
            let speed = horizontal ? velocityPoint.x * direction : velocityPoint.y
            if DetailSwipeBackPolicy.shouldFinish(
                mode: mode, axis: activeAxis, distance: distance, speed: speed,
                origin: touchOrigin, bounds: card.bounds
            ) {
                slideAway(card, axis: activeAxis, velocityPoint: velocityPoint)
            } else {
                springBack(card)
            }
        case .cancelled, .failed:
            springBack(card)
        default:
            break
        }
    }

    /// Lightens the dimming the system puts over the presenting page as
    /// the card moves aside.
    private func reveal(_ fraction: CGFloat) {
        presentingDimming.forEach { $0.alpha = 1 - fraction }
    }

    private var presentingDimming: [UIView] {
        guard let container = presented?.presentingViewController?.view.superview else { return [] }
        return container.subviews.filter { String(describing: type(of: $0)).contains("Dimming") }
    }

    /// Carry the snapshot back to the tapped artwork, or offscreen if the
    /// artwork has gone away. Dismiss the underlying cover without animation.
    private func slideAway(_ card: UIView, axis: DetailSwipeBackAxis, velocityPoint: CGPoint) {
        isDismissing = true
        guard let snapshot = dragSnapshot, let window = card.window else {
            if dragSnapshot != nil { restoreCard(card) }
            dismissWithoutAnimation()
            return
        }
        let swipeDirection = direction
        let currentFrameInWindow = snapshot.convert(snapshot.bounds, to: window)
        snapshot.center = CGPoint(x: currentFrameInWindow.midX, y: currentFrameInWindow.midY)
        snapshot.transform = CGAffineTransform(scaleX: snapshot.transform.a, y: snapshot.transform.d)
        window.addSubview(snapshot)
        dragSnapshot = nil
        hiddenCardSubviews.removeAll()

        let artwork: CGRect?
        if case .catalog(let sourceID?) = mode, !UIAccessibility.isReduceMotionEnabled {
            artwork = DetailArtworkAnchor.frame(for: sourceID, in: window)
        } else {
            artwork = nil
        }
        card.alpha = 0
        dismissWithoutAnimation()

        if let artwork {
            let scale = min(artwork.width / snapshot.bounds.width, artwork.height / snapshot.bounds.height)
            UIView.animate(withDuration: 0.34, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0) {
                snapshot.center = CGPoint(x: artwork.midX, y: artwork.midY)
                snapshot.transform = CGAffineTransform(scaleX: scale, y: scale)
            } completion: { _ in
                snapshot.removeFromSuperview()
            }
            UIView.animate(withDuration: 0.15, delay: 0.12, options: .curveEaseIn) {
                snapshot.alpha = 0
            }
            return
        }

        let remaining: CGFloat
        let velocity: CGFloat
        let targetX: CGFloat
        let targetY: CGFloat
        switch axis {
        case .horizontal:
            velocity = abs(velocityPoint.x)
            remaining = swipeDirection > 0
                ? max(window.bounds.maxX - currentFrameInWindow.minX, 1)
                : max(currentFrameInWindow.maxX - window.bounds.minX, 1)
            targetX = remaining * swipeDirection
            targetY = 0
        case .vertical:
            velocity = abs(velocityPoint.y)
            remaining = max(window.bounds.maxY - currentFrameInWindow.minY, 1)
            targetX = 0
            targetY = remaining
        }
        let duration = min(max(TimeInterval(remaining / max(velocity, 1)), 0.12), 0.25)
        UIView.animate(withDuration: duration, delay: 0, options: .curveEaseOut) {
            snapshot.center.x += targetX
            snapshot.center.y += targetY
        } completion: { _ in
            snapshot.removeFromSuperview()
        }
    }

    private func dismissWithoutAnimation() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, dismiss)
    }

    private func springBack(_ card: UIView) {
        guard let snapshot = dragSnapshot else { return }
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
            snapshot.transform = .identity
            self.reveal(0)
        } completion: { finished in
            guard finished, self.cardPan.state == .possible, !self.isDismissing else { return }
            self.restoreCard(card)
        }
    }

    private func restoreCard(_ card: UIView) {
        dragSnapshot?.removeFromSuperview()
        dragSnapshot = nil
        hiddenCardSubviews.forEach { $0.isHidden = false }
        hiddenCardSubviews.removeAll()
        card.backgroundColor = cardBackground
        cardBackground = nil
    }

    /// Sliders (such as the TV remote's scrubber and volume controls) own
    /// horizontal and diagonal drags directly and must never be stolen by
    /// card dismissal gestures.
    static func isInteractiveSliderTouch(_ view: UIView?, within root: UIView?) -> Bool {
        var current = view
        while let node = current, node !== root {
            if node is UISlider || String(describing: type(of: node)).contains("Slider") {
                return true
            }
            current = node.superview
        }
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === cardPan else { return true }
        // During spring-back the snapshot covers the real rails and sliders.
        // Restore hit testing before deciding who owns the next drag.
        if cardPan.state == .possible, let dragSnapshot, let card, !isDismissing {
            dragSnapshot.layer.removeAllAnimations()
            restoreCard(card)
            reveal(0)
        }
        touchOrigin = touch.location(in: card)
        return !Self.isInteractiveSliderTouch(touch.view, within: card)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === cardPan, !isDismissing, let card,
              navigation?.viewControllers.count == 1,
              presented?.presentedViewController == nil,
              !Self.isInteractiveSliderTouch(card.hitTest(touchOrigin, with: nil), within: card),
              let axis = DetailSwipeBackPolicy.beginAxis(
                velocity: cardPan.velocity(in: card),
                direction: direction,
                allowsVerticalPull: allowsVerticalPull
              )
        else { return false }
        switch axis {
        case .horizontal:
            guard !startsOnRailThatCanScrollBack(in: card) else { return false }
        case .vertical:
            guard !startsOnVerticalScrollViewNotAtTop(in: card) else { return false }
        }
        activeAxis = axis
        return true
    }

    /// A row that is scrolled away from its start takes the swipe and
    /// scrolls back first, as it does with the system back swipe.
    private func startsOnRailThatCanScrollBack(in card: UIView) -> Bool {
        var view = card.hitTest(touchOrigin, with: nil)
        while let current = view, current !== card {
            if let scrollView = current as? UIScrollView,
               scrollView.contentSize.width > scrollView.bounds.width + 1,
               scrollView.contentOffset.x > -scrollView.adjustedContentInset.left + 1 {
                return true
            }
            view = current.superview
        }
        return false
    }

    /// A vertically scrolled page takes downward drags to scroll back up first;
    /// pull-down dismissal begins only once the touched scroll view is at top.
    private func startsOnVerticalScrollViewNotAtTop(in card: UIView) -> Bool {
        var view = card.hitTest(touchOrigin, with: nil)
        while let current = view, current !== card {
            if let scrollView = current as? UIScrollView,
               scrollView.contentSize.height > scrollView.bounds.height + 1,
               !DetailDismissalPolicy.isAtTop(
                   offset: scrollView.contentOffset.y,
                   topInset: scrollView.adjustedContentInset.top
               ) {
                return true
            }
            view = current.superview
        }
        return false
    }

    /// Scrolling waits for the card swipe to decline, so a sideways swipe on
    /// a row that is already at its start (or a pull-down at top) moves the
    /// card instead of bouncing the scroll view. Sliders never wait for card
    /// dismissal so scrubbing and volume drags respond immediately.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === cardPan, let card,
              navigation?.viewControllers.count == 1,
              otherGestureRecognizer is UIPanGestureRecognizer,
              let otherView = otherGestureRecognizer.view,
              !Self.isInteractiveSliderTouch(otherView, within: card) else { return false }
        return otherView.isDescendant(of: card)
    }
}

/// Lets the system back swipe receive touches and start whenever there is a
/// page to return to. The system's own delegate refuses both while the
/// navigation bar is hidden.
private final class PopGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    private weak var navigation: UINavigationController?
    private weak var original: UIGestureRecognizerDelegate?

    init(navigation: UINavigationController, original: UIGestureRecognizerDelegate?) {
        self.navigation = navigation
        self.original = original
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let navigation, navigation.viewControllers.count > 1,
              navigation.transitionCoordinator == nil else { return false }
        return true
    }

    /// Leaves conflicts with scroll views and other gestures to the system.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        original?.gestureRecognizer?(gestureRecognizer, shouldRecognizeSimultaneouslyWith: otherGestureRecognizer) ?? false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        original?.gestureRecognizer?(gestureRecognizer, shouldRequireFailureOf: otherGestureRecognizer) ?? false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        original?.gestureRecognizer?(gestureRecognizer, shouldBeRequiredToFailBy: otherGestureRecognizer) ?? false
    }
}

private extension UIView {
    var nearestNavigationController: UINavigationController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let navigation = current as? UINavigationController { return navigation }
            responder = current.next
        }
        return nil
    }
}
#endif
