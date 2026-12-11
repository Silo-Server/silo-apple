#if os(iOS)
import SwiftUI
import UIKit

/// Allows the detail card's Close button to trigger the same horizontal
/// slide-away transition as the swipe-back gesture on non-zoom presentations,
/// falling back to the standard dismiss closure when zoom owns the transition.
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
    /// When `allowsFullScreenCover` is true (non-zoom full-screen covers on
    /// iOS 27.1+), sideways swipe interactively dismisses the cover; pass
    /// `allowsVerticalPull: true` (the default for full-screen covers) to also
    /// allow top pull-down dismissal.
    ///
    /// Apply to the card's root page, inside its navigation stack.
    func detailSwipeBack(
        allowsFullScreenCover: Bool = false,
        allowsVerticalPull: Bool? = nil,
        controller: DetailSwipeBackController? = nil,
        onDismiss: @escaping () -> Void
    ) -> some View {
        background(DetailSwipeBackInstaller(
            allowsFullScreenCover: allowsFullScreenCover,
            allowsVerticalPull: allowsVerticalPull,
            controller: controller,
            dismiss: onDismiss
        ))
    }
}

enum DetailSwipeBackAxis: Equatable {
    case horizontal
    case vertical
}

enum DetailSwipeBackPolicy {
    /// Decides whether a root-page drag should dismiss sideways or downward.
    /// Sheets let UIKit own pull-down (`allowsVerticalPull == false`);
    /// non-zoom full-screen covers handle both sideways swipe and pull-down.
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

    static func shouldCompleteVertical(translation: CGFloat, velocity: CGFloat, height: CGFloat) -> Bool {
        translation >= min(height * 0.25, 160) || (translation >= 35 && velocity >= 800)
    }
}

private struct DetailSwipeBackInstaller: UIViewRepresentable {
    let allowsFullScreenCover: Bool
    let allowsVerticalPull: Bool?
    let controller: DetailSwipeBackController?
    let dismiss: () -> Void

    func makeCoordinator() -> DetailSwipeBackCoordinator {
        DetailSwipeBackCoordinator()
    }

    func makeUIView(context: Context) -> InstallerView {
        context.coordinator.allowsFullScreenCover = allowsFullScreenCover
        context.coordinator.allowsVerticalPullOverride = allowsVerticalPull
        context.coordinator.dismiss = dismiss
        controller?.coordinator = context.coordinator
        controller?.fallbackDismiss = dismiss
        let view = InstallerView()
        view.coordinator = context.coordinator
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: InstallerView, context: Context) {
        context.coordinator.allowsFullScreenCover = allowsFullScreenCover
        context.coordinator.allowsVerticalPullOverride = allowsVerticalPull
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
    var allowsFullScreenCover = false
    var allowsVerticalPullOverride: Bool?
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
        // Sheets always get the card swipe. A zoom full-screen cover is dragged
        // away by the system's zoom transition (`allowsFullScreenCover == false`);
        // a non-zoom full-screen cover (iOS 27.1+) enables sideways swipe-back
        // (and optional top pull-down, disabled on detail cards) here.
        let isSheet = presented.sheetPresentationController != nil
        self.roundsCardWhileDragging = !isSheet && allowsFullScreenCover
        self.allowsVerticalPull = !isSheet && (allowsVerticalPullOverride ?? allowsFullScreenCover)
        guard self.card == nil else { return }
        guard presented.presentingViewController != nil,
              isSheet || allowsFullScreenCover,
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

    /// Programmatic dismiss (e.g. tapping the Close button) matching the
    /// horizontal swipe-back slide direction on non-zoom presentations.
    /// Slides a window-level snapshot while immediately dismissing SwiftUI
    /// underneath so live hosting views never transform or re-run safe-area /
    /// fold geometry observers mid-dismissal.
    @MainActor
    func dismissHorizontally() {
        guard !isDismissing else { return }
        guard let card, let window = card.window, !UIAccessibility.isReduceMotionEnabled else {
            dismiss()
            return
        }
        isDismissing = true
        let swipeDirection = direction
        let rounds = roundsCardWhileDragging
        // Let the navigation bar button's touch cycle finish cleanly before
        // tearing down the presented hosting controller.
        DispatchQueue.main.async { [weak self, weak card, weak window] in
            guard let self else { return }
            guard let card, let window,
                  let snapshot = card.snapshotView(afterScreenUpdates: false) else {
                self.isDismissing = false
                self.dismiss()
                return
            }
            let frameInWindow = card.convert(card.bounds, to: window)
            snapshot.frame = frameInWindow
            snapshot.isUserInteractionEnabled = false
            if rounds {
                snapshot.layer.cornerRadius = 28
                snapshot.layer.cornerCurve = .continuous
                snapshot.clipsToBounds = true
            }
            window.addSubview(snapshot)
            card.alpha = 0
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction, self.dismiss)

            let distance = swipeDirection > 0
                ? max(window.bounds.maxX - frameInWindow.minX, 1)
                : max(frameInWindow.maxX - window.bounds.minX, 1)
            UIView.animate(withDuration: 0.25, delay: 0, options: .curveEaseOut) {
                snapshot.transform = CGAffineTransform(translationX: distance * swipeDirection, y: 0)
            } completion: { _ in
                snapshot.removeFromSuperview()
            }
        }
    }

    private func prepareCardForDrag(_ card: UIView) {
        if let existing = dragSnapshot {
            existing.layer.removeAllAnimations()
            return
        }
        // Snapshot the card and slide the snapshot rather than transforming
        // live SwiftUI hosting subviews, which would invalidate safe-area
        // insets and fold divisions on every drag frame.
        if let snapshot = card.snapshotView(afterScreenUpdates: false) {
            let visibleSubviews = card.subviews.filter { !$0.isHidden }
            snapshot.frame = card.bounds
            snapshot.isUserInteractionEnabled = false
            if roundsCardWhileDragging {
                snapshot.layer.cornerRadius = 28
                snapshot.layer.cornerCurve = .continuous
                snapshot.clipsToBounds = true
            }
            for subview in visibleSubviews {
                subview.isHidden = true
            }
            hiddenCardSubviews = visibleSubviews
            card.addSubview(snapshot)
            dragSnapshot = snapshot
        } else if roundsCardWhileDragging {
            setDragCornerRadius(card, radius: 28)
        }
        // The card's container paints a background that stays put while
        // its contents move; hide it so the page underneath shows.
        if cardBackground == nil { cardBackground = card.backgroundColor }
        card.backgroundColor = .clear
    }

    @objc private func handleCardPan(_ pan: UIPanGestureRecognizer) {
        guard let card, !isDismissing else { return }
        let translationPoint = pan.translation(in: card.superview)
        let velocityPoint = pan.velocity(in: card.superview)
        let width = max(card.bounds.width, 1)
        let height = max(card.bounds.height, 1)
        switch pan.state {
        case .began:
            prepareCardForDrag(card)
        case .changed:
            switch activeAxis {
            case .horizontal:
                let translation = max(0, translationPoint.x * direction)
                offset(card, x: translation * direction, y: 0)
                reveal(min(translation / width, 1))
            case .vertical:
                let translation = max(0, translationPoint.y)
                offset(card, x: 0, y: translation)
                reveal(min(translation / height, 1))
            }
        case .ended:
            switch activeAxis {
            case .horizontal:
                let translation = max(0, translationPoint.x * direction)
                let velocity = velocityPoint.x * direction
                if DetailSwipeBackPolicy.shouldComplete(translation: translation, velocity: velocity, width: width) {
                    slideAway(card, axis: .horizontal, velocityPoint: velocityPoint)
                } else {
                    springBack(card)
                }
            case .vertical:
                let translation = max(0, translationPoint.y)
                let velocity = velocityPoint.y
                if DetailSwipeBackPolicy.shouldCompleteVertical(translation: translation, velocity: velocity, height: height) {
                    slideAway(card, axis: .vertical, velocityPoint: velocityPoint)
                } else {
                    springBack(card)
                }
            }
        case .cancelled, .failed:
            springBack(card)
        default:
            break
        }
    }

    /// Moves the drag snapshot when available (leaving live SwiftUI subviews
    /// untransformed), or falls back to moving card subviews directly.
    private func offset(_ card: UIView, x: CGFloat, y: CGFloat) {
        let transform = CGAffineTransform(translationX: x, y: y)
        if let dragSnapshot {
            dragSnapshot.transform = transform
        } else {
            card.subviews.forEach { $0.transform = transform }
        }
    }

    private func setDragCornerRadius(_ card: UIView, radius: CGFloat) {
        for subview in card.subviews {
            subview.layer.cornerRadius = radius
            subview.layer.cornerCurve = .continuous
            subview.clipsToBounds = radius > 0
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

    /// Slides the card the rest of the way, then closes it without the
    /// system animation, which would first put the card back in place.
    private func slideAway(_ card: UIView, axis: DetailSwipeBackAxis, velocityPoint: CGPoint) {
        isDismissing = true
        let swipeDirection = direction
        if let snapshot = dragSnapshot, let window = card.window {
            let currentFrameInWindow = snapshot.convert(snapshot.bounds, to: window)
            snapshot.transform = .identity
            snapshot.frame = currentFrameInWindow
            snapshot.isUserInteractionEnabled = false
            window.addSubview(snapshot)
            dragSnapshot = nil
            hiddenCardSubviews.removeAll()

            card.alpha = 0
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction, self.dismiss)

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
                snapshot.transform = CGAffineTransform(translationX: targetX, y: targetY)
            } completion: { _ in
                snapshot.removeFromSuperview()
            }
            return
        }

        let currentTransform = card.subviews.first?.transform ?? .identity
        let remaining: CGFloat
        let velocity: CGFloat
        let targetX: CGFloat
        let targetY: CGFloat
        switch axis {
        case .horizontal:
            velocity = abs(velocityPoint.x)
            remaining = max(card.bounds.width - abs(currentTransform.tx), 1)
            targetX = (card.window?.bounds.width ?? card.bounds.width) * swipeDirection
            targetY = 0
        case .vertical:
            velocity = abs(velocityPoint.y)
            remaining = max(card.bounds.height - abs(currentTransform.ty), 1)
            targetX = 0
            targetY = card.window?.bounds.height ?? card.bounds.height
        }
        let duration = min(max(TimeInterval(remaining / max(velocity, 1)), 0.12), 0.25)
        UIView.animate(withDuration: duration, delay: 0, options: .curveEaseOut) {
            self.offset(card, x: targetX, y: targetY)
            self.presentingDimming.forEach { $0.alpha = 0 }
        } completion: { _ in
            card.alpha = 0
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction, self.dismiss)
        }
    }

    private func springBack(_ card: UIView) {
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
            self.offset(card, x: 0, y: 0)
            self.presentingDimming.forEach { $0.alpha = 1 }
        } completion: { _ in
            guard self.cardPan.state == .possible, !self.isDismissing else { return }
            if let snapshot = self.dragSnapshot {
                snapshot.removeFromSuperview()
                self.dragSnapshot = nil
                for subview in self.hiddenCardSubviews {
                    subview.isHidden = false
                }
                self.hiddenCardSubviews.removeAll()
            } else if self.roundsCardWhileDragging {
                self.setDragCornerRadius(card, radius: 0)
            }
            if let background = self.cardBackground {
                card.backgroundColor = background
                self.cardBackground = nil
            }
        }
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
        return !Self.isInteractiveSliderTouch(touch.view, within: card)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === cardPan, !isDismissing, let card,
              navigation?.viewControllers.count == 1,
              presented?.presentedViewController == nil,
              !Self.isInteractiveSliderTouch(card.hitTest(cardPan.location(in: card), with: nil), within: card),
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
        var view = card.hitTest(cardPan.location(in: card), with: nil)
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
        var view = card.hitTest(cardPan.location(in: card), with: nil)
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
