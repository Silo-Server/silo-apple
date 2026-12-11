#if !os(tvOS)
import SwiftUI

/// What a movie or series hero needs to draw the viewer's own rating. Only
/// pages that can rate pass one (see `ItemDetailViewModel.canRate`).
struct PhoneRatingSlot {
    /// The page's saved rating (optimistic while a write runs).
    let score: RatingScore
    /// Marks the chip with the accent outline while unrated.
    let isWatched: Bool
    let controller: PhoneRatingController
}

extension View {
    /// Hosts a title page's rating control: a tap anywhere outside the open
    /// row commits it, as does the page going away; removals show the Undo
    /// toast at the bottom. `savedScore` is the page's saved rating and
    /// `write` saves one (nil removes it).
    func phoneRatingPage(
        _ controller: PhoneRatingController,
        savedScore: RatingScore,
        hasToolbarRatingButton: Bool = false,
        write: @escaping (Int?) -> Void
    ) -> some View {
        modifier(PhoneRatingPageHost(
            controller: controller,
            savedScore: savedScore,
            hasToolbarRatingButton: hasToolbarRatingButton,
            write: write
        ))
    }
}

private struct PhoneRatingPageHost: ViewModifier {
    let controller: PhoneRatingController
    let savedScore: RatingScore
    let hasToolbarRatingButton: Bool
    let write: (Int?) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection
    #if os(iOS)
    @State private var isPageVisible = false
    #endif

    func body(content: Content) -> some View {
        content
            .coordinateSpace(.named(PhoneRatingController.pageSpace))
            #if os(iOS)
            .background {
                DuoToolbarRatingGestureBridge(
                    controller: controller,
                    savedScore: savedScore,
                    isRightToLeft: layoutDirection == .rightToLeft,
                    isActive: isPageVisible && hasToolbarRatingButton
                )
                .allowsHitTesting(false)
            }
            .overlay {
                DuoToolbarRatingOverlay(controller: controller)
            }
            .onChange(of: hasToolbarRatingButton) { _, hasButton in
                guard !hasButton else { return }
                controller.toolbarAnchorGlobalFrame = .null
                if controller.isToolbarDragging {
                    controller.cancelToolbarDrag()
                } else if controller.isToolbarOverlayOpen {
                    controller.commit()
                }
            }
            #endif
            .simultaneousGesture(
                SpatialTapGesture(coordinateSpace: .named(PhoneRatingController.pageSpace))
                    .onEnded { controller.pageTapped(at: $0.location) },
                including: controller.editor.isOpen && !controller.isToolbarDragging ? .all : .subviews
            )
            .undoToast(toast) {
                controller.undo()
            } onTimeout: { id in
                controller.dismissRemoval(id: id)
            }
            .onAppear {
                #if os(iOS)
                isPageVisible = true
                #endif
                controller.send = write
            }
            .onDisappear {
                #if os(iOS)
                isPageVisible = false
                #endif
                controller.commit()
            }
    }

    /// The removal toast, while the rating it removed is still gone. A
    /// removal the server refused puts the rating back and hides it.
    private var toast: UndoToastContent? {
        guard let removal = controller.editor.removal,
              !controller.editor.shown(saved: savedScore).isRated else { return nil }
        return UndoToastContent(
            id: removal.id,
            message: AppLanguage.string(.detailRatingRemoved, locale: locale),
            actionTitle: AppLanguage.string(.detailRatingUndo, locale: locale)
        )
    }
}

/// The hero line under the facts: the external scores and, after them, the
/// rating chip, which opens into the rating row in place. The line keeps one
/// height in both states so nothing below it moves, and scores drop from the
/// end before the chip loses room.
struct PhoneRatingLine: View {
    let ratings: [DisplayRating]
    let ratingSize: CGFloat
    /// The most scores shown; they drop from the end when the line is short.
    let ratingLimit: Int
    let alignment: Alignment
    let slot: PhoneRatingSlot

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Namespace private var starSpace
    @State private var width: CGFloat = 0

    private var controller: PhoneRatingController { slot.controller }
    private var isOpen: Bool { controller.editor.isOpen }
    /// At accessibility text sizes the open row takes two lines, and the
    /// line keeps that height closed too.
    private var stacksRow: Bool { dynamicTypeSize.isAccessibilitySize }
    private var shownScore: RatingScore { controller.editor.shown(saved: slot.score) }
    private var lineHeight: CGFloat {
        stacksRow ? PhoneRatingRowFit.lineHeight * 2 + PhoneRatingRowFit.gap : PhoneRatingRowFit.lineHeight
    }

    var body: some View {
        ZStack(alignment: alignment) {
            if isOpen {
                PhoneRatingRow(
                    controller: controller,
                    fit: PhoneRatingRowFit(width: width, stacked: stacksRow),
                    stacked: stacksRow,
                    starSpace: reduceMotion ? nil : starSpace
                )
                .transition(swapTransition)
            } else {
                closedLine
                    .transition(swapTransition)
            }
        }
        // A flexible frame with no minimum grows to its content, so a full
        // size row on a narrower line (the open iPhone Duo's 304pt column)
        // would widen the line, be measured at that width, and never shrink.
        // A zero minimum keeps the line at the width it is given.
        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: alignment)
        .frame(height: lineHeight)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : SiloTheme.springAnimation, value: isOpen)
        .animation(reduceMotion ? nil : SiloTheme.springAnimation, value: shownScore)
        .onChange(of: slot.score) { _, _ in controller.savedRatingChanged() }
        #if os(iOS)
        .sensoryFeedback(.impact(weight: .medium), trigger: controller.savedCount)
        .sensoryFeedback(.impact(weight: .light), trigger: controller.removedCount)
        #endif
    }

    /// The outgoing layout clears quickly and the incoming one fades in just
    /// behind it, so the scores and the stars never sit on top of each other
    /// while the star and the value travel. Reduce Motion keeps a plain
    /// cross-fade.
    private var swapTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity.animation(.easeOut(duration: 0.16).delay(0.06)),
            removal: .opacity.animation(.easeOut(duration: 0.08))
        )
    }

    private var closedLine: some View {
        HStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                ForEach(Array(DisplayRating.rowCandidates(ratings, limit: ratingLimit).enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, rating in
                            RatingEntryView(rating: rating, size: ratingSize)
                        }
                    }
                    .padding(.trailing, 14)
                }
                // With no room for any score the chip sits alone.
                Color.clear.frame(width: 0, height: 0)
            }
            .foregroundStyle(Color.siloOnSurface)

            PhoneRatingChip(
                score: shownScore,
                isWatched: slot.isWatched,
                starSpace: reduceMotion ? nil : starSpace
            ) {
                controller.open(saved: shownScore)
            }
            .layoutPriority(1)
        }
    }
}

#if os(iOS)
/// Native toolbar item for rating a movie or series from iPhone Duo's trailing
/// vertical action rail. Stays a plain SwiftUI `Button` so iOS 27 keeps it
/// grouped inside the vertical Liquid Glass sidebar capsule alongside Remote
/// and More; `DuoToolbarRatingGestureBridge` locates its rendered `UIControl`
/// in the floating bar (without requiring VoiceOver) and handles continuous
/// press-and-slide directly off the star.
struct PhoneRatingToolbarButton: View {
    let slot: PhoneRatingSlot

    @Environment(\.locale) private var locale

    private var controller: PhoneRatingController { slot.controller }
    private var shownScore: RatingScore { controller.editor.shown(saved: slot.score) }
    private var isRated: Bool { shownScore.isRated }

    static func accessibilityLabel(for score: RatingScore, locale: Locale) -> String {
        score.isRated
            ? AppLanguage.string(.detailRatingA11YYours(score.display(locale: locale)), locale: locale)
            : AppLanguage.string(.detailRatingA11YRateThis, locale: locale)
    }

    var body: some View {
        Button {
            if let window = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap(\.windows)
                .first(where: \.isKeyWindow),
               let frame = DuoToolbarRatingGestureBridge.findStarButtonFrame(
                   in: window,
                   expectedLabel: Self.accessibilityLabel(for: shownScore, locale: locale)
               ) {
                controller.toolbarAnchorGlobalFrame = frame
            }
            controller.toggleToolbarOverlay(saved: shownScore)
        } label: {
            Label {
                Text(
                    isRated
                        ? shownScore.display(locale: locale)
                        : AppLanguage.string(.detailRatingRate, locale: locale)
                )
            } icon: {
                Image(systemName: isRated ? "star.fill" : "star")
                    .foregroundStyle(isRated ? Color.siloRatingStar : Color.primary)
            }
        }
        .tint(isRated ? Color.siloRatingStar : nil)
        .accessibilityLabel(Text(Self.accessibilityLabel(for: shownScore, locale: locale)))
        .accessibilityHint(isRated ? Text(.detailRatingA11YChange) : Text(verbatim: ""))
        .onChange(of: slot.score) { _, _ in controller.savedRatingChanged() }
        .onDisappear { controller.toolbarAnchorGlobalFrame = .null }
        .sensoryFeedback(.impact(weight: .light), trigger: controller.toolbarDragOpenedCount)
        .sensoryFeedback(.impact(weight: .medium), trigger: controller.savedCount)
        .sensoryFeedback(.impact(weight: .light), trigger: controller.removedCount)
    }
}

/// Attaches a surgical window-level recognizer while a detail page is mounted
/// so touching down on the native vertical-sidebar star button and sliding left
/// blooms and scrubs `DuoToolbarRatingOverlay` in one continuous gesture without
/// turning the toolbar item into a custom view (which iOS 27 evicts from the
/// vertical sidebar pill).
struct DuoToolbarRatingGestureBridge: UIViewRepresentable {
    let controller: PhoneRatingController
    let savedScore: RatingScore
    let isRightToLeft: Bool
    let isActive: Bool

    @Environment(\.locale) private var locale

    func makeCoordinator() -> Coordinator {
        Coordinator(
            controller: controller,
            savedScore: savedScore,
            isRightToLeft: isRightToLeft,
            isActive: isActive,
            locale: locale
        )
    }

    func makeUIView(context: Context) -> BridgeView {
        let view = BridgeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        context.coordinator.bridgeView = view
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateUIView(_ uiView: BridgeView, context: Context) {
        context.coordinator.controller = controller
        context.coordinator.savedScore = savedScore
        context.coordinator.isRightToLeft = isRightToLeft
        context.coordinator.isActive = isActive
        context.coordinator.locale = locale
        context.coordinator.bridgeView = uiView
        if isActive, let window = uiView.window {
            context.coordinator.attach(to: window)
        } else {
            context.coordinator.detach()
        }
    }

    static func dismantleUIView(_ uiView: BridgeView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class BridgeView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?

        var isCoveredByPresentedModal: Bool {
            var responder: UIResponder? = next
            while let current = responder {
                if let vc = current as? UIViewController {
                    return vc.presentedViewController != nil
                        || vc.navigationController?.presentedViewController != nil
                }
                responder = current.next
            }
            return false
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }

    /// Finds the rendered `PhoneRatingToolbarButton` in `window` (or any visible
    /// sibling window in the same scene) without requiring VoiceOver/AXRuntime.
    ///
    /// Uses three tiers in priority order:
    /// 1. Exact `accessibilityLabel` match on a `UIControl` (when AX is active).
    /// 2. Non-AX CoreUI `UIImage` symbol inspection (`star` / `star.fill`) on
    ///    `UIButton` or `UIImageView` near the vertical bar edge.
    /// 3. Structural fallback locating the topmost control in the tightly grouped
    ///    trailing vertical pill (`★`, `Remote`, `•••`), which sits at a 52pt
    ///    vertical pitch distinct from the standalone Close/Play circles above it.
    @MainActor
    static func findStarButtonFrame(in window: UIWindow, expectedLabel: String) -> CGRect? {
        findStarButton(in: window, expectedLabel: expectedLabel)?.frame
    }

    @MainActor
    static func findStarButton(in window: UIWindow, expectedLabel: String) -> (frame: CGRect, owningWindow: UIWindow)? {
        let windows = candidateWindows(primary: window)
        for candidate in windows {
            if let raw = findStarControlByAccessibilityLabel(in: candidate, expectedLabel: expectedLabel) {
                return (normalizedToolbarHitFrame(candidate.convert(raw, to: window)), candidate)
            }
        }
        for candidate in windows {
            if let raw = findStarRawFrameBySymbolImage(in: candidate) {
                return (normalizedToolbarHitFrame(candidate.convert(raw, to: window)), candidate)
            }
        }
        for candidate in windows {
            if let raw = findStarRawFrameByVerticalBarStructure(in: candidate) {
                return (normalizedToolbarHitFrame(candidate.convert(raw, to: window)), candidate)
            }
        }
        return nil
    }

    @MainActor
    static func findStarButtonFrameBySymbolImage(in window: UIWindow) -> CGRect? {
        for candidate in candidateWindows(primary: window) {
            if let raw = findStarRawFrameBySymbolImage(in: candidate) {
                return normalizedToolbarHitFrame(candidate.convert(raw, to: window))
            }
        }
        return nil
    }

    @MainActor
    static func findStarButtonFrameByVerticalBarStructure(in window: UIWindow) -> CGRect? {
        for candidate in candidateWindows(primary: window) {
            if let raw = findStarRawFrameByVerticalBarStructure(in: candidate) {
                return normalizedToolbarHitFrame(candidate.convert(raw, to: window))
            }
        }
        return nil
    }

    static func isStarSymbolImage(_ image: UIImage) -> Bool {
        if image.accessibilityIdentifier == "star" || image.accessibilityIdentifier == "star.fill" {
            return true
        }
        guard image.isSymbolImage else { return false }
        let description = String(describing: image)
        return description.contains("symbol(system: star)")
            || description.contains("symbol(system: star.fill)")
            || description.contains("named(star)")
            || description.contains("named(star.fill)")
    }

    @MainActor
    private static func candidateWindows(primary: UIWindow) -> [UIWindow] {
        var windows: [UIWindow] = [primary]
        if let sceneWindows = primary.windowScene?.windows {
            for candidate in sceneWindows.reversed()
            where candidate !== primary && !candidate.isHidden && candidate.alpha >= 0.01 {
                windows.append(candidate)
            }
        }
        return windows
    }

    private static func normalizedToolbarHitFrame(_ rawFrame: CGRect) -> CGRect {
        let hitWidth = max(44, rawFrame.width)
        let hitHeight = max(44, rawFrame.height)
        return CGRect(
            x: rawFrame.midX - hitWidth / 2,
            y: rawFrame.midY - hitHeight / 2,
            width: hitWidth,
            height: hitHeight
        )
    }

    @MainActor
    private static func findStarControlByAccessibilityLabel(in window: UIWindow, expectedLabel: String) -> CGRect? {
        var match: CGRect?

        func visit(_ view: UIView) {
            if view.isHidden || view.alpha < 0.01 { return }
            if let control = view as? UIControl, control.accessibilityLabel == expectedLabel {
                let frame = control.convert(control.bounds, to: window)
                if window.bounds.intersects(frame),
                   frame.width >= 12, frame.width <= 96, frame.height >= 12, frame.height <= 96 {
                    match = frame
                    return
                }
            }
            for subview in view.subviews {
                visit(subview)
                if match != nil { return }
            }
        }

        visit(window)
        return match
    }

    @MainActor
    private static func findStarRawFrameBySymbolImage(in window: UIWindow) -> CGRect? {
        let edgeMargin: CGFloat = 140
        let windowWidth = window.bounds.width
        var buttonMatch: CGRect?
        var imageViewMatch: CGRect?

        func visit(_ view: UIView) {
            if view.isHidden || view.alpha < 0.01 { return }
            if let button = view as? UIButton {
                let images = [button.currentImage, button.image(for: .normal), button.configuration?.image].compactMap { $0 }
                if images.contains(where: isStarSymbolImage) {
                    let frame = button.convert(button.bounds, to: window)
                    let nearEdge = frame.maxX >= windowWidth - edgeMargin || frame.minX <= edgeMargin
                    if nearEdge, window.bounds.intersects(frame),
                       frame.width >= 12, frame.width <= 96, frame.height >= 12, frame.height <= 96 {
                        buttonMatch = frame
                        return
                    }
                }
            } else if let imageView = view as? UIImageView {
                let matchesIdentifier = imageView.accessibilityIdentifier == "star"
                    || imageView.accessibilityIdentifier == "star.fill"
                let matchesImage = imageView.image.map(isStarSymbolImage) ?? false
                if matchesIdentifier || matchesImage {
                    let frame = imageView.convert(imageView.bounds, to: window)
                    let nearEdge = frame.maxX >= windowWidth - edgeMargin || frame.minX <= edgeMargin
                    if nearEdge, window.bounds.intersects(frame),
                       frame.width >= 10, frame.width <= 72, frame.height >= 10, frame.height <= 72 {
                        imageViewMatch = frame
                    }
                }
            }
            for subview in view.subviews {
                visit(subview)
                if buttonMatch != nil { return }
            }
        }

        visit(window)
        return buttonMatch ?? imageViewMatch
    }

    @MainActor
    private static func findStarRawFrameByVerticalBarStructure(in window: UIWindow) -> CGRect? {
        let edgeMargin: CGFloat = 140
        let windowWidth = window.bounds.width
        var edgeControls: [CGRect] = []

        func visit(_ view: UIView) {
            if view.isHidden || view.alpha < 0.01 { return }
            if let control = view as? UIControl {
                let frame = control.convert(control.bounds, to: window)
                let nearEdge = frame.maxX >= windowWidth - edgeMargin || frame.minX <= edgeMargin
                if nearEdge, window.bounds.intersects(frame),
                   frame.width >= 16, frame.width <= 96, frame.height >= 16, frame.height <= 96 {
                    let duplicate = edgeControls.contains { existing in
                        abs(existing.midX - frame.midX) <= 16 && abs(existing.midY - frame.midY) <= 16
                    }
                    if !duplicate {
                        edgeControls.append(frame)
                    }
                }
            }
            for subview in view.subviews {
                visit(subview)
            }
        }

        visit(window)
        let sorted = edgeControls.sorted { $0.midY < $1.midY }
        // The grouped trailing action pill stacks ★, Remote, and ••• at ~52pt
        // center-to-center; standalone Close and Play circles sit >= 60pt away.
        for index in 0..<sorted.count {
            let current = sorted[index]
            let hasGroupedNeighborBelow = sorted[(index + 1)...].contains { next in
                let dy = next.midY - current.midY
                return dy >= 36 && dy <= 58 && abs(next.midX - current.midX) <= 12
            }
            if hasGroupedNeighborBelow {
                return current
            }
        }
        return nil
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var controller: PhoneRatingController
        var savedScore: RatingScore
        var isRightToLeft: Bool
        var isActive: Bool {
            didSet {
                recognizer.isEnabled = isActive
            }
        }
        var locale: Locale
        weak var bridgeView: BridgeView?

        private weak var attachedWindow: UIWindow?
        private lazy var recognizer: ToolbarStarSlideRecognizer = {
            let rec = ToolbarStarSlideRecognizer(target: self, action: #selector(handleSlide(_:)))
            rec.delegate = self
            rec.cancelsTouchesInView = true
            rec.delaysTouchesBegan = false
            rec.isEnabled = isActive
            rec.resolveStarFrame = { [weak self] window in
                guard let self,
                      self.isActive,
                      self.bridgeView?.isCoveredByPresentedModal != true else { return nil }
                let shown = self.controller.editor.shown(saved: self.savedScore)
                let expected = PhoneRatingToolbarButton.accessibilityLabel(for: shown, locale: self.locale)
                return DuoToolbarRatingGestureBridge.findStarButtonFrame(in: window, expectedLabel: expected)
            }
            rec.onStarTouchDown = { [weak self] frame in
                self?.controller.toolbarAnchorGlobalFrame = frame
            }
            return rec
        }()

        init(
            controller: PhoneRatingController,
            savedScore: RatingScore,
            isRightToLeft: Bool,
            isActive: Bool,
            locale: Locale
        ) {
            self.controller = controller
            self.savedScore = savedScore
            self.isRightToLeft = isRightToLeft
            self.isActive = isActive
            self.locale = locale
        }

        func attach(to window: UIWindow?) {
            guard isActive, let window else {
                detach()
                return
            }
            let shown = controller.editor.shown(saved: savedScore)
            let expected = PhoneRatingToolbarButton.accessibilityLabel(for: shown, locale: locale)
            let targetWindow = DuoToolbarRatingGestureBridge.findStarButton(in: window, expectedLabel: expected)?.owningWindow ?? window
            guard attachedWindow !== targetWindow else { return }
            detach()
            targetWindow.addGestureRecognizer(recognizer)
            attachedWindow = targetWindow
        }

        func detach() {
            if let attachedWindow {
                attachedWindow.removeGestureRecognizer(recognizer)
            }
            attachedWindow = nil
        }

        /// Allow coexistence with `_UIButtonBarButton`'s tap/pointer recognizers
        /// while preventing `UIPanGestureRecognizer`s (scroll views and zoom
        /// sheet dismissal) from dragging the page once a star hold/slide starts.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            !(otherGestureRecognizer is UIPanGestureRecognizer)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            recognizer.isTrackingStarTouch && (otherGestureRecognizer is UIPanGestureRecognizer)
        }

        @objc private func handleSlide(_ recognizer: ToolbarStarSlideRecognizer) {
            let shown = controller.editor.shown(saved: savedScore)
            let anchorFrame = recognizer.capturedAnchorFrame ?? controller.toolbarAnchorGlobalFrame
            let windowMidX = (recognizer.view as? UIWindow ?? recognizer.view?.window ?? attachedWindow)?.bounds.midX
            let anchorOnPhysicalRight: Bool? = if !anchorFrame.isNull, let windowMidX {
                anchorFrame.midX >= windowMidX
            } else {
                nil
            }
            switch recognizer.state {
            case .began:
                if let frame = recognizer.capturedAnchorFrame {
                    controller.toolbarAnchorGlobalFrame = frame
                }
                controller.beginToolbarDrag(saved: shown)
                controller.updateToolbarDrag(
                    globalX: recognizer.latestGlobalPoint.x,
                    isRightToLeft: isRightToLeft,
                    anchorOnPhysicalRight: anchorOnPhysicalRight
                )
            case .changed:
                controller.updateToolbarDrag(
                    globalX: recognizer.latestGlobalPoint.x,
                    isRightToLeft: isRightToLeft,
                    anchorOnPhysicalRight: anchorOnPhysicalRight
                )
            case .ended:
                controller.updateToolbarDrag(
                    globalX: recognizer.latestGlobalPoint.x,
                    isRightToLeft: isRightToLeft,
                    anchorOnPhysicalRight: anchorOnPhysicalRight
                )
                controller.endToolbarDrag()
            case .cancelled:
                controller.cancelToolbarDrag()
            default:
                break
            }
        }
    }

    /// Fails immediately on touches outside the native sidebar star button so it
    /// has zero impact on scrolling or other controls. Inside the star button:
    /// - Quick tap (< `holdActivationDelay` and < `ratingTapSlop`): fails on lift
    ///   so the native `Button` action toggles the pinned floating bar.
    /// - Long press (`>= holdActivationDelay`) OR immediate drag (`>= ratingTapSlop`):
    ///   claims the touch, blooms the floating rating bar right beside the star,
    ///   and streams global X across the window until release.
    final class ToolbarStarSlideRecognizer: UIGestureRecognizer {
        /// Hold duration before a press on the star blooms the rating bar
        /// while the finger is still down so the viewer can drag immediately.
        static let holdActivationDelay: TimeInterval = 0.18

        var resolveStarFrame: ((UIWindow) -> CGRect?)?
        var onStarTouchDown: ((CGRect) -> Void)?

        private var startPoint: CGPoint?
        private var holdTimer: Timer?
        private(set) var latestGlobalPoint: CGPoint = .zero
        private(set) var capturedAnchorFrame: CGRect?
        private var beganDragging = false

        var isTrackingStarTouch: Bool { startPoint != nil }

        deinit {
            holdTimer?.invalidate()
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            guard startPoint == nil,
                  touches.count == 1,
                  let touch = touches.first,
                  let window = view as? UIWindow ?? view?.window,
                  let starFrame = resolveStarFrame?(window) else {
                state = .failed
                return
            }
            let point = touch.location(in: window)
            guard starFrame.insetBy(dx: -8, dy: -8).contains(point) else {
                state = .failed
                return
            }
            capturedAnchorFrame = starFrame
            onStarTouchDown?(starFrame)
            startPoint = point
            latestGlobalPoint = point
            beganDragging = false
            scheduleHoldTimer()
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            guard let start = startPoint,
                  let touch = touches.first,
                  let window = view as? UIWindow ?? view?.window else { return }
            let point = touch.location(in: window)
            latestGlobalPoint = point
            if beganDragging {
                state = .changed
                return
            }
            if hypot(point.x - start.x, point.y - start.y) >= ratingTapSlop {
                cancelHoldTimer()
                beganDragging = true
                state = .began
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            cancelHoldTimer()
            if let touch = touches.first, let window = view as? UIWindow ?? view?.window {
                latestGlobalPoint = touch.location(in: window)
            }
            state = beganDragging ? .ended : .failed
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            cancelHoldTimer()
            state = beganDragging ? .cancelled : .failed
        }

        override func reset() {
            super.reset()
            cancelHoldTimer()
            startPoint = nil
            latestGlobalPoint = .zero
            capturedAnchorFrame = nil
            beganDragging = false
        }

        private func scheduleHoldTimer() {
            cancelHoldTimer()
            let timer = Timer(timeInterval: Self.holdActivationDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.activateFromHold()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            holdTimer = timer
        }

        private func cancelHoldTimer() {
            holdTimer?.invalidate()
            holdTimer = nil
        }

        @MainActor
        private func activateFromHold() {
            holdTimer = nil
            guard startPoint != nil, !beganDragging, state == .possible else { return }
            beganDragging = true
            state = .began
        }
    }
}

/// Logical layout parameters for `DuoToolbarRatingOverlay`, converting the
/// toolbar star's physical window edge into SwiftUI's directional alignment,
/// padding, scale anchor, and `HStack` order so the floating capsule always
/// tucks directly beside the vertical rail in both LTR and RTL locales.
struct DuoToolbarRatingPlacement: Equatable {
    /// True when the rail sits on SwiftUI's logical trailing side (physical
    /// right in LTR, physical left in RTL).
    let anchorOnLogicalTrailing: Bool
    let leadingPadding: CGFloat
    let trailingPadding: CGFloat
    let topPadding: CGFloat

    var alignment: Alignment {
        anchorOnLogicalTrailing ? .topTrailing : .topLeading
    }

    var scaleAnchor: UnitPoint {
        anchorOnLogicalTrailing ? .trailing : .leading
    }

    static func resolve(
        anchor: CGRect,
        overlayFrame: CGRect,
        isRightToLeft: Bool,
        anchorCenterToCapsuleEdge: CGFloat = DuoToolbarRatingOverlay.anchorCenterToCapsuleEdge,
        capsuleHeight: CGFloat = DuoToolbarRatingOverlay.capsuleHeight
    ) -> Self {
        let anchorOnPhysicalRight = anchor.midX >= overlayFrame.midX
        // SwiftUI mirrors `.leading`/`.trailing` in RTL, so converting physical
        // side via XOR keeps the capsule anchored to the same physical rail.
        let anchorOnLogicalTrailing = anchorOnPhysicalRight != isRightToLeft

        let halfHeight = capsuleHeight / 2
        let localMidY = min(
            max(anchor.midY - overlayFrame.minY, halfHeight + 12),
            max(overlayFrame.height - halfHeight - 12, halfHeight + 12)
        )
        let physicalEdgeInset: CGFloat = if anchorOnPhysicalRight {
            max(-24, overlayFrame.maxX - (anchor.midX - anchorCenterToCapsuleEdge))
        } else {
            max(-24, (anchor.midX + anchorCenterToCapsuleEdge) - overlayFrame.minX)
        }
        return Self(
            anchorOnLogicalTrailing: anchorOnLogicalTrailing,
            leadingPadding: anchorOnLogicalTrailing ? 12 : physicalEdgeInset,
            trailingPadding: anchorOnLogicalTrailing ? physicalEdgeInset : 12,
            topPadding: max(12, localMidY - halfHeight)
        )
    }
}

/// Floating Liquid Glass rating capsule anchored directly beside iPhone Duo's
/// trailing vertical star button. Hosted inside `PhoneRatingPageHost` rather
/// than a UIKit popover so a continuous long-press-and-slide starting on the
/// toolbar star never loses touch tracking.
private struct DuoToolbarRatingOverlay: View {
    let controller: PhoneRatingController

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection

    /// Half-width of iOS 27's 48pt vertical Liquid Glass pill plus an 8pt gap
    /// so the floating rating capsule tucks right beside the star button.
    static let anchorCenterToCapsuleEdge: CGFloat = 32
    static let capsuleHeight: CGFloat = 56

    private var isOpen: Bool {
        controller.isToolbarOverlayOpen
    }

    private func resolvedAnchorFrame(in overlayFrame: CGRect) -> CGRect {
        let anchor = controller.toolbarAnchorGlobalFrame
        if !anchor.isNull, anchor.width > 0, anchor.height > 0 {
            return anchor
        }
        // Fallback positioned over the Duo vertical bar slot (~48pt inset from
        // the window's trailing edge) so the capsule always lands beside ★
        // rather than overlapping it even before geometry reports.
        let windowBounds = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.bounds ?? overlayFrame
        let isRTL = layoutDirection == .rightToLeft
        let midX = isRTL ? windowBounds.minX + 48 : windowBounds.maxX - 48
        return CGRect(x: midX - 22, y: windowBounds.minY + 186, width: 44, height: 44)
    }

    var body: some View {
        GeometryReader { proxy in
            let overlayFrame = proxy.frame(in: .global)
            if isOpen, overlayFrame.width > 0 {
                let anchor = resolvedAnchorFrame(in: overlayFrame)
                let placement = DuoToolbarRatingPlacement.resolve(
                    anchor: anchor,
                    overlayFrame: overlayFrame,
                    isRightToLeft: layoutDirection == .rightToLeft
                )

                DuoFloatingRatingBar(
                    controller: controller,
                    anchorOnLogicalTrailing: placement.anchorOnLogicalTrailing
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: placement.alignment)
                .padding(.trailing, placement.trailingPadding)
                .padding(.leading, placement.leadingPadding)
                .padding(.top, placement.topPadding)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .scale(scale: 0.72, anchor: placement.scaleAnchor)
                            .combined(with: .opacity)
                )
            }
        }
        .ignoresSafeArea()
        .animation(reduceMotion ? .easeInOut(duration: 0.16) : .spring(response: 0.30, dampingFraction: 0.78), value: isOpen)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: controller.isToolbarDragging)
        .allowsHitTesting(isOpen && !controller.isToolbarDragging)
    }
}

/// The floating Liquid Glass star bar beside the Duo right rail. Keeps the
/// numeric readout on the side away from the rail so the viewer's thumb never
/// covers the live score while sliding across the 5 stars.
private struct DuoFloatingRatingBar: View {
    let controller: PhoneRatingController
    let anchorOnLogicalTrailing: Bool

    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var draft: RatingScore { controller.editor.draft }
    private var isDragging: Bool { controller.isToolbarDragging }
    private var fit: PhoneRatingRowFit { PhoneRatingRowFit(cell: PhoneRatingRowFit.fullCell, showsReadout: true) }

    var body: some View {
        HStack(spacing: 8) {
            if anchorOnLogicalTrailing {
                if !isDragging, draft.isRated {
                    clearButton
                }
                readout
                starsTrack
                if !isDragging {
                    doneButton
                }
            } else {
                if !isDragging {
                    doneButton
                }
                starsTrack
                readout
                if !isDragging, draft.isRated {
                    clearButton
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 56)
        .siloGlass(in: Capsule(), tint: .black.opacity(0.32), interactive: !isDragging)
        .shadow(color: .black.opacity(0.34), radius: 18, y: 8)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(PhoneRatingController.pageSpace))
        } action: { frame in
            controller.openRowFrame = frame
        }
        .onDisappear {
            controller.openRowFrame = .null
            controller.toolbarTrackGlobalFrame = .null
        }
    }

    private var starsTrack: some View {
        PhoneRatingTrack(
            draft: draft,
            fit: fit,
            starSpace: nil,
            includesLeadingInset: false,
            onStarsGlobalFrameChange: { frame in
                controller.toolbarTrackGlobalFrame = frame
            },
            onChange: { controller.setDraft($0) },
            onDone: { controller.commit() },
            onCancel: { controller.cancel() }
        )
    }

    private var readout: some View {
        Group {
            if draft.isRated {
                Text(draft.display(locale: locale))
                    .siloScaledFont(size: 16, weight: .bold, relativeTo: .callout)
                    .monospacedDigit()
                    .foregroundStyle(Color.siloRatingStar)
                    .contentTransition(.numericText(value: draft.stars))
            } else {
                Image(systemName: isDragging && controller.hasToolbarDragScrubbed ? "xmark.circle.fill" : "minus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.45))
            }
        }
        .frame(width: PhoneRatingRowFit.readoutWidth)
        .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: draft)
        .accessibilityHidden(true)
    }

    private var clearButton: some View {
        Button { controller.clear() } label: {
            Text(.detailRatingClear)
                .siloScaledFont(size: 13, weight: .medium, relativeTo: .footnote)
                .foregroundStyle(RatingPalette.clearText)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(minHeight: PhoneRatingRowFit.controlHeight)
                .background(Capsule().fill(Color.white.opacity(0.12)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(.detailRatingA11YRemove))
    }

    private var doneButton: some View {
        Button { controller.commit() } label: {
            Image(systemName: "checkmark")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(RatingPalette.doneGlyph)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.white))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(.commonDone))
    }
}
#endif

/// The open row's measurements: the design's 332pt row, with star cells
/// shrinking from 36pt to 28pt on a narrower line, then the readout dropping.
struct PhoneRatingRowFit: Equatable {
    static let lineHeight: CGFloat = 44
    static let gap: CGFloat = 6
    static let clearWidth: CGFloat = 52
    static let controlHeight: CGFloat = 36
    static let trackInset: CGFloat = 16
    static let readoutWidth: CGFloat = 30
    static let doneSize: CGFloat = 36
    static let fullCell: CGFloat = 36
    static let minimumCell: CGFloat = 28
    /// Below this a cell stops shrinking even without the readout.
    static let smallestCell: CGFloat = 22

    let cell: CGFloat
    let showsReadout: Bool

    /// `width` is the line's; 0 (not measured yet) gives the full row.
    /// `stacked` puts the track on a line of its own.
    init(width: CGFloat, stacked: Bool = false) {
        guard width > 0 else {
            self.init(cell: Self.fullCell, showsReadout: true)
            return
        }
        if stacked {
            let cell = (width - Self.trackInset) / CGFloat(RatingScore.starCount)
            self.init(cell: min(Self.fullCell, max(Self.smallestCell, cell)), showsReadout: true)
            return
        }
        let buttons = Self.clearWidth + Self.doneSize + Self.trackInset
        let withReadout = (width - buttons - Self.readoutWidth - 3 * Self.gap) / CGFloat(RatingScore.starCount)
        if withReadout >= Self.minimumCell {
            self.init(cell: min(Self.fullCell, withReadout), showsReadout: true)
        } else {
            let withoutReadout = (width - buttons - 2 * Self.gap) / CGFloat(RatingScore.starCount)
            self.init(cell: min(Self.fullCell, max(Self.smallestCell, withoutReadout)), showsReadout: false)
        }
    }

    init(cell: CGFloat, showsReadout: Bool) {
        self.cell = cell
        self.showsReadout = showsReadout
    }

    /// The design's 32pt star in a 36pt cell.
    var starSize: CGFloat { (cell * 32 / 36).rounded() }
    var trackWidth: CGFloat { Self.trackInset + cell * CGFloat(RatingScore.starCount) }
}

private enum RatingPalette {
    static let mutedText = Color(hex: "#A9ADB8")
    static let chipBorder = Color(hex: "#2A2E38")
    static let nudgeFill = Color(hex: "#1A1D25")
    static let clearFill = Color(hex: "#1C1F26")
    static let clearText = Color(hex: "#C9CCD3")
    static let doneGlyph = Color(hex: "#0B0D12")
}

private let ratingStarMatchID = "rating-star"
/// Track movement under this is a tap, not a drag.
private let ratingTapSlop: CGFloat = 6
private let ratingValueMatchID = "rating-value"

// MARK: - Chip

/// The closed control: "Rate" with an outline star, an accent outline when
/// the title is watched but unrated, or "You ★ 4.5" once rated.
private struct PhoneRatingChip: View {
    let score: RatingScore
    let isWatched: Bool
    let starSpace: Namespace.ID?
    let action: () -> Void

    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo: .subheadline) private var starSize: CGFloat = 15
    @ScaledMetric(relativeTo: .subheadline) private var height: CGFloat = 32

    private var isRated: Bool { score.isRated }
    private var nudges: Bool { isWatched && !isRated }

    private var valueWeight: Font.Weight {
        if isRated { return .bold }
        return nudges ? .semibold : .medium
    }

    private var borderColor: Color {
        if isRated { return .clear }
        return nudges ? .siloRatingStar : RatingPalette.chipBorder
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isRated {
                    Text(.detailRatingYou)
                        .siloScaledFont(size: 14, weight: .medium, relativeTo: .subheadline)
                        .foregroundStyle(RatingPalette.mutedText)
                }
                star
                    .frame(width: starSize, height: starSize)
                    .matchedRating(ratingStarMatchID, starSpace)
                Text(isRated ? score.display(locale: locale) : AppLanguage.string(.detailRatingRate, locale: locale))
                    .siloScaledFont(
                        size: isRated ? 16 : 14,
                        weight: valueWeight,
                        relativeTo: .subheadline
                    )
                    .monospacedDigit()
                    .foregroundStyle(isRated || nudges ? Color.white : RatingPalette.mutedText)
                    .contentTransition(.numericText(value: score.stars))
                    .matchedRating(ratingValueMatchID, isRated ? starSpace : nil)
            }
            .lineLimit(1)
            .padding(.horizontal, isRated ? 2 : 11)
            .frame(height: min(height, 40))
            .background(Capsule().fill(nudges ? RatingPalette.nudgeFill : Color.clear))
            .overlay(
                Capsule().strokeBorder(borderColor, lineWidth: 1)
            )
            .frame(minHeight: PhoneRatingRowFit.lineHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(
            isRated
                ? Text(.detailRatingA11YYours(score.display(locale: locale)))
                : Text(.detailRatingA11YRateThis)
        )
        .accessibilityHint(isRated ? Text(.detailRatingA11YChange) : Text(verbatim: ""))
    }

    /// The design's chip star: stroked at 2 of its 24 units, filled when rated.
    private var star: some View {
        ZStack {
            if isRated {
                RatingStarShape().fill(Color.siloRatingStar)
            }
            RatingStarShape().stroke(
                isRated || nudges ? Color.siloRatingStar : RatingPalette.mutedText,
                style: StrokeStyle(lineWidth: starSize * 2 / 24, lineJoin: .round)
            )
        }
    }
}

// MARK: - Open row

/// Clear, the star track, the draft's readout and Done.
private struct PhoneRatingRow: View {
    let controller: PhoneRatingController
    let fit: PhoneRatingRowFit
    let stacked: Bool
    let starSpace: Namespace.ID?

    @Environment(\.locale) private var locale
    /// The readout grows with the text only on the stacked row, which has
    /// the room; the one-line row keeps the design's 30pt.
    @ScaledMetric(relativeTo: .callout) private var stackedReadoutWidth: CGFloat = PhoneRatingRowFit.readoutWidth

    private var draft: RatingScore { controller.editor.draft }

    var body: some View {
        Group {
            if stacked {
                VStack(spacing: PhoneRatingRowFit.gap) {
                    // Balances the track's leading inset so the stars centre.
                    track.padding(.trailing, PhoneRatingRowFit.trackInset)
                    HStack(spacing: PhoneRatingRowFit.gap) {
                        clearButton
                        readout
                        doneButton
                    }
                    .frame(height: PhoneRatingRowFit.lineHeight)
                }
            } else {
                HStack(spacing: PhoneRatingRowFit.gap) {
                    clearButton
                    track
                    if fit.showsReadout { readout }
                    doneButton
                }
            }
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(PhoneRatingController.pageSpace))
        } action: { frame in
            controller.openRowFrame = frame
        }
        .onDisappear { controller.openRowFrame = .null }
    }

    private var track: some View {
        PhoneRatingTrack(
            draft: draft,
            fit: fit,
            starSpace: starSpace,
            onChange: { controller.setDraft($0) },
            onDone: { controller.commit() },
            onCancel: { controller.cancel() }
        )
    }

    private var clearButton: some View {
        Button { controller.clear() } label: {
            Text(.detailRatingClear)
                .siloScaledFont(size: 13, weight: .medium, relativeTo: .footnote)
                .foregroundStyle(RatingPalette.clearText)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(minWidth: PhoneRatingRowFit.clearWidth, minHeight: PhoneRatingRowFit.controlHeight)
                .background(Capsule().fill(RatingPalette.clearFill))
                .frame(minHeight: PhoneRatingRowFit.lineHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        // Keeps its place while the draft has no stars, so the track never shifts.
        .opacity(draft.isRated ? 1 : 0)
        .allowsHitTesting(draft.isRated)
        .accessibilityHidden(!draft.isRated)
        .accessibilityLabel(Text(.detailRatingA11YRemove))
        .animation(.easeInOut(duration: 0.15), value: draft.isRated)
    }

    private var readout: some View {
        Text(draft.isRated ? draft.display(locale: locale) : "")
            .siloScaledFont(size: 16, weight: .bold, relativeTo: .callout)
            .monospacedDigit()
            .foregroundStyle(Color.white)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .matchedRating(ratingValueMatchID, starSpace)
            .frame(width: stacked ? stackedReadoutWidth : PhoneRatingRowFit.readoutWidth)
            .accessibilityHidden(true)
    }

    private var doneButton: some View {
        Button { controller.commit() } label: {
            Image(systemName: "checkmark")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(RatingPalette.doneGlyph)
                .frame(width: PhoneRatingRowFit.doneSize, height: PhoneRatingRowFit.doneSize)
                .background(Circle().fill(Color.white))
                .frame(width: PhoneRatingRowFit.lineHeight, height: PhoneRatingRowFit.lineHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The hit area is wider than the circle; keep the circle on the grid.
        .padding(.horizontal, -(PhoneRatingRowFit.lineHeight - PhoneRatingRowFit.doneSize) / 2)
        .accessibilityLabel(Text(.commonDone))
    }
}

// MARK: - Track

/// Five stars the viewer drags across or taps. A drag follows the finger in
/// half stars; a tap fills the star under it, and tapping the star that
/// already is the whole value steps it to its half. The draft is all it
/// changes; the row commits.
private struct PhoneRatingTrack: View {
    let draft: RatingScore
    let fit: PhoneRatingRowFit
    let starSpace: Namespace.ID?
    var includesLeadingInset = true
    var onStarsGlobalFrameChange: ((CGRect) -> Void)? = nil
    let onChange: (RatingScore) -> Void
    let onDone: () -> Void
    let onCancel: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.locale) private var locale
    @FocusState private var isFocused: Bool
    @AccessibilityFocusState private var isAccessibilityFocused: Bool
    /// One counter per star; each bump pops that star once.
    @State private var pops = Array(repeating: 0, count: RatingScore.starCount)

    private var leadingInset: CGFloat {
        includesLeadingInset ? PhoneRatingRowFit.trackInset : 0
    }

    private var resolvedWidth: CGFloat {
        leadingInset + fit.cell * CGFloat(RatingScore.starCount)
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<RatingScore.starCount, id: \.self) { index in
                RatingStarView(fill: draft.fill(ofStar: index), size: fit.starSize)
                    .keyframeAnimator(initialValue: CGFloat(1), trigger: pops[index]) { star, scale in
                        star.scaleEffect(scale)
                    } keyframes: { _ in
                        SpringKeyframe(1.18, duration: 0.08, spring: .snappy)
                        SpringKeyframe(1, duration: 0.1, spring: .smooth)
                    }
                    .matchedRating(ratingStarMatchID, index == 0 ? starSpace : nil)
                    .frame(width: fit.cell, height: PhoneRatingRowFit.lineHeight)
            }
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            onStarsGlobalFrameChange?(frame)
        }
        .padding(.leading, leadingInset)
        .frame(width: resolvedWidth, height: PhoneRatingRowFit.lineHeight)
        .contentShape(Rectangle())
        .ratingTrackInput(
            leadingOffset: { x in
                // Measured from the first cell's leading edge.
                RatingScore.leadingOffset(
                    x: x,
                    width: resolvedWidth,
                    isRightToLeft: layoutDirection == .rightToLeft && Self.locationsStartAtLeft
                ) - leadingInset
            },
            onDrag: { x in
                onChange(RatingScore.fromTrack(x: x, cellWidth: fit.cell))
            },
            onTap: { x in
                onChange(RatingScore.tapped(x: x, cellWidth: fit.cell, current: draft))
            }
        )
        .onChange(of: draft) { old, new in
            guard !reduceMotion else { return }
            for index in 0..<RatingScore.starCount
            where new.fill(ofStar: index) == .full && old.fill(ofStar: index) != .full {
                pops[index] += 1
            }
        }
        #if os(iOS)
        .sensoryFeedback(trigger: draft) { _, new in
            // The ends are felt a little firmer than each half star between.
            new.isRated && !new.isMax ? .selection : .impact(weight: .light)
        }
        #endif
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            let forward: Bool
            switch press.key {
            case .upArrow: forward = true
            case .downArrow: forward = false
            case .rightArrow: forward = layoutDirection == .leftToRight
            default: forward = layoutDirection == .rightToLeft
            }
            onChange(forward ? draft.steppedUp : draft.steppedDown)
            return .handled
        }
        .onKeyPress(.return) { onDone(); return .handled }
        .onKeyPress(.escape) { onCancel(); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(.detailRatingA11YLabel))
        .accessibilityValue(Text(draft.accessibilityValue(locale: locale)))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onChange(draft.steppedUp)
            case .decrement: onChange(draft.steppedDown)
            @unknown default: break
            }
        }
        .accessibilityAction(.escape) { onCancel() }
        .accessibilityFocused($isAccessibilityFocused)
        .onAppear {
            isFocused = true
            isAccessibilityFocused = true
        }
    }

    /// Whether the input below reports x from the track's left edge even
    /// right to left. UIKit's touch locations do (checked on an iOS 27
    /// simulator in Arabic: the fill ran from the wrong end until mirrored).
    #if os(iOS)
    private static let locationsStartAtLeft = true
    #else
    private static let locationsStartAtLeft = false
    #endif
}

private extension View {
    /// The chip's star and the track's first star share one identity, as do
    /// the chip's value and the readout, so each travels between the two as
    /// the row opens and closes. Nil (Reduce Motion) leaves the plain
    /// cross-fade.
    @ViewBuilder
    func matchedRating(_ id: String, _ namespace: Namespace.ID?) -> some View {
        if let namespace {
            matchedGeometryEffect(id: id, in: namespace, properties: .position)
        } else {
            self
        }
    }
}

// MARK: - Track input

private extension View {
    /// Drag and tap on the star track. `leadingOffset` turns a location's x
    /// in the track's own coordinates into the distance the score math
    /// expects.
    func ratingTrackInput(
        leadingOffset: @escaping (_ x: CGFloat) -> CGFloat,
        onDrag: @escaping (CGFloat) -> Void,
        onTap: @escaping (CGFloat) -> Void
    ) -> some View {
        #if os(iOS)
        gesture(RatingTrackGesture(leadingOffset: leadingOffset, onDrag: onDrag, onTap: onTap))
        #else
        modifier(RatingTrackDrag(leadingOffset: leadingOffset, onDrag: onDrag, onTap: onTap))
        #endif
    }
}

#if os(iOS)
/// A tap or a horizontal drag on the track. The drag claims the touch once it
/// has moved 6pt more sideways than up or down, ahead of the page's scroll; a
/// clearly vertical movement fails it, so the page scrolls. Once claimed it
/// keeps tracking wherever the finger goes.
private struct RatingTrackGesture: UIGestureRecognizerRepresentable {
    let leadingOffset: (CGFloat) -> CGFloat
    let onDrag: (CGFloat) -> Void
    let onTap: (CGFloat) -> Void

    func makeUIGestureRecognizer(context: Context) -> Recognizer {
        Recognizer()
    }

    func handleUIGestureRecognizerAction(_ recognizer: Recognizer, context: Context) {
        let x = leadingOffset(context.converter.localLocation.x)
        switch recognizer.state {
        case .began, .changed:
            onDrag(x)
        case .ended:
            recognizer.endedAsTap ? onTap(x) : onDrag(x)
        default:
            break
        }
    }

    final class Recognizer: UIGestureRecognizer {
        private var start: CGPoint?
        private(set) var endedAsTap = false

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            guard start == nil, touches.count == 1, let touch = touches.first else {
                if state == .possible { state = .failed }
                return
            }
            start = touch.location(in: view)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            guard let start, let point = touches.first?.location(in: view) else { return }
            guard state == .possible else {
                state = .changed
                return
            }
            let dx = point.x - start.x
            let dy = point.y - start.y
            guard dx * dx + dy * dy >= ratingTapSlop * ratingTapSlop else { return }
            state = abs(dx) >= abs(dy) ? .began : .failed
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            switch state {
            case .possible:
                endedAsTap = true
                state = .ended
            case .began, .changed:
                state = .ended
            default:
                break
            }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            state = state == .possible ? .failed : .cancelled
        }

        override func reset() {
            super.reset()
            start = nil
            endedAsTap = false
        }
    }
}
#else
/// Click and click-drag on the Mac: under `ratingTapSlop` of movement is a
/// click.
private struct RatingTrackDrag: ViewModifier {
    let leadingOffset: (CGFloat) -> CGFloat
    let onDrag: (CGFloat) -> Void
    let onTap: (CGFloat) -> Void

    @State private var isDragging = false

    func body(content: Content) -> some View {
        content
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let moved = hypot(value.translation.width, value.translation.height)
                        guard isDragging || moved >= ratingTapSlop else { return }
                        isDragging = true
                        onDrag(leadingOffset(value.location.x))
                    }
                    .onEnded { value in
                        let x = leadingOffset(value.location.x)
                        isDragging ? onDrag(x) : onTap(x)
                        isDragging = false
                    }
            )
    }
}
#endif
#endif
