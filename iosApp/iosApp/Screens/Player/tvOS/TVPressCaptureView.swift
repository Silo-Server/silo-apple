#if os(tvOS)
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Bridges the Siri Remote's press lifecycle into SwiftUI. `.onMoveCommand`
/// only exposes single press events with no way to distinguish a held
/// press from a tap, so seek-mode entry — where we want a long press to
/// enter a persistent seek session and a short press to trigger a quick
/// skip — isn't expressible in pure SwiftUI. This representable hosts a
/// focusable `UIView` that overrides `pressesBegan` / `pressesEnded` /
/// `pressesCancelled` and reports each arrow press as either a tap (released
/// before the hold threshold) or a hold begin (crossed the threshold while
/// still held). It also reports Select presses and touch-surface contact.
struct TVPressCaptureView: UIViewRepresentable {
    enum ArrowDirection: Hashable {
        case left, right, up, down
    }

    /// Press + release within the hold threshold.
    var onArrowTap: (ArrowDirection) -> Void = { _ in }
    /// Crossed the threshold while still held — seek session should start.
    var onArrowHoldBegin: (ArrowDirection) -> Void = { _ in }
    /// The held arrow came up. tvOS goes on moving focus until then.
    var onArrowHoldEnd: (ArrowDirection) -> Void = { _ in }
    /// Finger contact with the Siri Remote touch surface, without requiring
    /// the clickpad/Select button to be pressed.
    var onTouchSurfaceContactBegan: () -> Void = {}
    var onTouchSurfaceContactEnded: () -> Void = {}
    var onTouchSurfaceContactCancelled: () -> Void = {}
    /// Select (center button) press. Menu is intentionally not intercepted
    /// so SwiftUI's `.onExitCommand` chain continues to own it.
    var onSelect: () -> Void = {}

    func makeUIView(context: Context) -> PressCaptureUIView {
        let v = PressCaptureUIView()
        apply(to: v)
        return v
    }

    func updateUIView(_ uiView: PressCaptureUIView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to view: PressCaptureUIView) {
        view.onArrowTap = onArrowTap
        view.onArrowHoldBegin = onArrowHoldBegin
        view.onArrowHoldEnd = onArrowHoldEnd
        view.onTouchSurfaceContactBegan = onTouchSurfaceContactBegan
        view.onTouchSurfaceContactEnded = onTouchSurfaceContactEnded
        view.onTouchSurfaceContactCancelled = onTouchSurfaceContactCancelled
        view.onSelect = onSelect
    }
}

/// Window-level press gesture bridge for places where SwiftUI owns focus but
/// we still need press lifecycle. Unlike `TVPressCaptureView`, this view does
/// not need to become focused; UIKit gesture recognizers attached to the window
/// observe the remote press while SwiftUI keeps rendering the focused scrubber.
struct TVDirectionalPressGestureView: UIViewRepresentable {
    var isActive: Bool
    var onSwipeStep: ((TVPressCaptureView.ArrowDirection) -> Bool)?
    var onSwipeEnd: (_ cancelled: Bool) -> Void = { _ in }
    var onArrowTap: (TVPressCaptureView.ArrowDirection) -> Void = { _ in }
    var onArrowHoldBegin: (TVPressCaptureView.ArrowDirection) -> Void = { _ in }
    var onArrowHoldEnd: (TVPressCaptureView.ArrowDirection, _ cancelled: Bool) -> Void = { _, _ in }

    func makeUIView(context: Context) -> DirectionalPressGestureUIView {
        let view = DirectionalPressGestureUIView()
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: DirectionalPressGestureUIView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to view: DirectionalPressGestureUIView) {
        view.onSwipeStep = onSwipeStep
        view.onSwipeEnd = onSwipeEnd
        view.isActive = isActive
        view.onArrowTap = onArrowTap
        view.onArrowHoldBegin = onArrowHoldBegin
        view.onArrowHoldEnd = onArrowHoldEnd
    }
}

/// Up and Down over the player, where a tap and a hold mean different things.
enum TVVerticalPress {
    /// Longer than the hold on Left and Right: a slow press must stay a press.
    static let holdThreshold: TimeInterval = 0.5
}

/// Watches Up and Down while SwiftUI's own controls have focus. tvOS moves
/// focus as the button goes down, so `onBegan` runs at that moment and lets the
/// caller remember which control had it.
struct TVVerticalPressObserver: UIViewRepresentable {
    var isActive: Bool
    var onBegan: () -> Void = {}
    var onTap: (TVPressCaptureView.ArrowDirection) -> Void = { _ in }
    var onHold: (TVPressCaptureView.ArrowDirection) -> Void = { _ in }
    /// The held button came up. tvOS goes on moving focus until then.
    var onRelease: () -> Void = {}

    func makeUIView(context: Context) -> VerticalPressObserverUIView {
        let view = VerticalPressObserverUIView()
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: VerticalPressObserverUIView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to view: VerticalPressObserverUIView) {
        view.recognizer.isActive = isActive
        view.recognizer.onBegan = onBegan
        view.recognizer.onTap = onTap
        view.recognizer.onHold = onHold
        view.recognizer.onRelease = onRelease
    }
}

final class VerticalPressObserverUIView: UIView, UIGestureRecognizerDelegate {
    let recognizer = VerticalPressRecognizer(target: nil, action: nil)
    private weak var attachedWindow: UIWindow?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard attachedWindow !== window else { return }
        attachedWindow?.removeGestureRecognizer(recognizer)
        recognizer.drop()
        attachedWindow = window
        recognizer.delegate = self
        window?.addGestureRecognizer(recognizer)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

/// Only looks on. It never recognizes, so it takes no press from the focus engine.
final class VerticalPressRecognizer: UIGestureRecognizer {
    var isActive = false
    var onBegan: () -> Void = {}
    var onTap: (TVPressCaptureView.ArrowDirection) -> Void = { _ in }
    var onHold: (TVPressCaptureView.ArrowDirection) -> Void = { _ in }
    var onRelease: () -> Void = {}
    private var isHeld = false
    private var holdTimer: DispatchWorkItem?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        allowedPressTypes = [UIPress.PressType.upArrow, .downArrow].map { NSNumber(value: $0.rawValue) }
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    func drop() {
        holdTimer?.cancel()
        holdTimer = nil
        guard isHeld else { return }
        isHeld = false
        onRelease()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) {
        guard isActive, let direction = Self.direction(presses) else { return }
        drop()
        onBegan()
        let timer = DispatchWorkItem { [weak self] in
            guard let self, holdTimer != nil else { return }
            holdTimer = nil
            guard isActive else { return }
            isHeld = true
            onHold(direction)
        }
        holdTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + TVVerticalPress.holdThreshold, execute: timer)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent) {
        let waited = holdTimer != nil
        drop()
        if waited, isActive, let direction = Self.direction(presses) { onTap(direction) }
        state = .failed
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent) {
        drop()
        state = .failed
    }

    private static func direction(_ presses: Set<UIPress>) -> TVPressCaptureView.ArrowDirection? {
        for press in presses {
            if press.type == .upArrow { return .up }
            if press.type == .downArrow { return .down }
        }
        return nil
    }
}

/// A flick Up or Down over the picture, reported once the finger has left. By
/// then the flick can't carry focus on through the controls it opens.
struct TVVerticalSwipeObserver: UIViewRepresentable {
    var isActive: Bool
    /// A finger rests on the touch surface, or left it.
    var onTouch: (Bool) -> Void = { _ in }
    var onSwipe: () -> Void

    func makeUIView(context: Context) -> VerticalSwipeObserverUIView {
        let view = VerticalSwipeObserverUIView()
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ uiView: VerticalSwipeObserverUIView, context: Context) {
        uiView.isActive = isActive
        uiView.onTouch = onTouch
        uiView.onSwipe = onSwipe
    }
}

final class VerticalSwipeObserverUIView: UIView, UIGestureRecognizerDelegate {
    /// About a third of the touch surface. A click moves the finger a little too.
    static let minimumDistance: CGFloat = 300

    var isActive = false
    var onSwipe: () -> Void = {}
    var onTouch: (Bool) -> Void = { _ in }
    private var isTouched = false
    private weak var attachedWindow: UIWindow?
    private lazy var touch: UILongPressGestureRecognizer = {
        let touch = UILongPressGestureRecognizer(target: self, action: #selector(touched))
        touch.minimumPressDuration = TVPlayerMetrics.touchRests
        touch.allowableMovement = .greatestFiniteMagnitude
        touch.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        touch.allowedPressTypes = []
        touch.cancelsTouchesInView = false
        touch.delegate = self
        return touch
    }()
    private lazy var pan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        pan.cancelsTouchesInView = false
        pan.delegate = self
        return pan
    }()

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard attachedWindow !== window else { return }
        attachedWindow?.removeGestureRecognizer(pan)
        attachedWindow?.removeGestureRecognizer(touch)
        attachedWindow = window
        window?.addGestureRecognizer(pan)
        window?.addGestureRecognizer(touch)
        // The end of a touch under way no longer gets here.
        if window == nil { note(false) }
    }

    @objc private func touched() {
        switch touch.state {
        case .began: if isActive { note(true) }
        case .ended, .cancelled, .failed: note(false)
        default: break
        }
    }

    private func note(_ now: Bool) {
        guard isTouched != now else { return }
        isTouched = now
        onTouch(now)
    }

    static func isVertical(_ translation: CGPoint) -> Bool {
        abs(translation.y) >= minimumDistance && abs(translation.y) > 2 * abs(translation.x)
    }

    @objc private func panned() {
        guard pan.state == .ended, isActive, Self.isVertical(pan.translation(in: attachedWindow)) else { return }
        onSwipe()
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

/// Two presses of Play/Pause within a moment go to the last channel. The first
/// has paused already, so an ordinary press never waits.
@MainActor
struct TVDoublePlayPause {
    static let window: TimeInterval = 0.4
    private var firstAt: TimeInterval?

    /// Whether this press is the second of two. `now` counts in seconds of uptime.
    mutating func press(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if let firstAt, now - firstAt <= Self.window {
            self.firstAt = nil
            return true
        }
        firstAt = now
        return false
    }

    mutating func forget() { firstAt = nil }
}

/// Window-level trackpad pan bridge. SwiftUI on tvOS only surfaces the Siri
/// Remote touch surface as discrete `.onMoveCommand` steps, so continuous
/// drag-the-playhead scrubbing needs a `UIPanGestureRecognizer` reading the
/// indirect touch stream. Attached to the window (like
/// `TVDirectionalPressGestureView`) so SwiftUI keeps owning focus while the
/// pan translation streams through the callbacks.
struct TVPanCaptureView: UIViewRepresentable {
    var isActive: Bool
    var onPanBegan: () -> Void = {}
    /// Incremental horizontal translation (points) since the last change.
    var onPanChanged: (CGFloat) -> Void = { _ in }
    var onPanEnded: () -> Void = {}

    func makeUIView(context: Context) -> PanCaptureUIView {
        let view = PanCaptureUIView()
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: PanCaptureUIView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to view: PanCaptureUIView) {
        view.isActive = isActive
        view.onPanBegan = onPanBegan
        view.onPanChanged = onPanChanged
        view.onPanEnded = onPanEnded
    }
}

final class PanCaptureUIView: UIView, UIGestureRecognizerDelegate {
    var isActive: Bool = false
    var onPanBegan: () -> Void = {}
    var onPanChanged: (CGFloat) -> Void = { _ in }
    var onPanEnded: () -> Void = {}

    private weak var attachedWindow: UIWindow?
    private var panRecognizer: UIPanGestureRecognizer?
    private var lastTranslationX: CGFloat = 0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Leaving the window (nil) must tear the recognizer off the old
        // window deterministically rather than waiting for deinit.
        if window == nil {
            detachRecognizer()
        } else {
            attachRecognizerIfNeeded()
        }
    }

    deinit {
        detachRecognizer()
    }

    private func attachRecognizerIfNeeded() {
        guard let window, attachedWindow !== window else { return }
        detachRecognizer()
        attachedWindow = window

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        pan.cancelsTouchesInView = false
        pan.delegate = self
        window.addGestureRecognizer(pan)
        panRecognizer = pan
    }

    private func detachRecognizer() {
        if let attachedWindow, let panRecognizer {
            attachedWindow.removeGestureRecognizer(panRecognizer)
        }
        panRecognizer = nil
        attachedWindow = nil
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            guard isActive else { return }
            lastTranslationX = recognizer.translation(in: attachedWindow).x
            onPanBegan()
        case .changed:
            guard isActive else { return }
            let x = recognizer.translation(in: attachedWindow).x
            onPanChanged(x - lastTranslationX)
            lastTranslationX = x
        case .ended, .cancelled, .failed:
            // Deliver the end even if `isActive` dropped mid-gesture (e.g.
            // the scrub was cancelled under the finger) so the SwiftUI side
            // never gets stuck thinking a pan is still in flight.
            onPanEnded()
        default:
            break
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        isActive
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

/// Converts cumulative Siri Remote translations into discrete adjustments.
/// Keep the unused distance between samples, including when a fast gesture
/// crosses several stops before UIKit sends another update.
struct TVSettingsSwipe {
    private static let pointsPerStep: CGFloat = 120
    private enum Axis { case undecided, horizontal, ignored }
    private var axis = Axis.undecided
    private var anchor: CGFloat = 0

    mutating func move(to translation: CGPoint, step: (TVPressCaptureView.ArrowDirection) -> Bool) {
        let x = translation.x
        if axis == .undecided {
            guard max(abs(x), abs(translation.y)) >= Self.pointsPerStep else { return }
            axis = abs(x) > 2 * abs(translation.y) ? .horizontal : .ignored
        }
        guard axis == .horizontal else { return }
        while abs(x - anchor) >= Self.pointsPerStep {
            let right = x > anchor
            guard step(right ? .right : .left) else {
                // Discard overscroll so reversing at either end responds immediately.
                anchor = x
                return
            }
            anchor += right ? Self.pointsPerStep : -Self.pointsPerStep
        }
    }
}

final class DirectionalPressGestureUIView: UIView, UIGestureRecognizerDelegate {
    var isActive: Bool = false
    private var swipe = TVSettingsSwipe()
    var onSwipeEnd: (_ cancelled: Bool) -> Void = { _ in }
    var onSwipeStep: ((TVPressCaptureView.ArrowDirection) -> Bool)? {
        didSet {
            guard (onSwipeStep == nil) != (oldValue == nil) else { return }
            detachRecognizers()
            attachRecognizersIfNeeded()
        }
    }
    var onArrowTap: (TVPressCaptureView.ArrowDirection) -> Void = { _ in }
    var onArrowHoldBegin: (TVPressCaptureView.ArrowDirection) -> Void = { _ in }
    var onArrowHoldEnd: (TVPressCaptureView.ArrowDirection, _ cancelled: Bool) -> Void = { _, _ in }

    private static let holdThreshold: TimeInterval = 0.3

    private weak var attachedWindow: UIWindow?
    private var recognizers: [UIGestureRecognizer] = []

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Same teardown contract as PanCaptureUIView: leaving the window
        // detaches from the old window immediately, not at deinit.
        if window == nil {
            detachRecognizers()
        } else {
            attachRecognizersIfNeeded()
        }
    }

    deinit {
        detachRecognizers()
    }

    private func attachRecognizersIfNeeded() {
        guard let window, attachedWindow !== window else { return }
        detachRecognizers()
        attachedWindow = window

        if onSwipeStep != nil {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSwipe(_:)))
            pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
            pan.allowedPressTypes = []
            pan.cancelsTouchesInView = false
            pan.delegate = self
            window.addGestureRecognizer(pan)
            recognizers.append(pan)
        }

        for direction in [TVPressCaptureView.ArrowDirection.left, .right] {
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            tap.allowedPressTypes = [NSNumber(value: pressType(for: direction).rawValue)]
            tap.delegate = self
            tap.name = gestureName(for: direction)

            let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleHold(_:)))
            hold.allowedPressTypes = [NSNumber(value: pressType(for: direction).rawValue)]
            hold.minimumPressDuration = Self.holdThreshold
            hold.delegate = self
            hold.name = gestureName(for: direction)

            if onSwipeStep != nil {
                tap.allowedTouchTypes = []
                hold.allowedTouchTypes = []
            }
            tap.require(toFail: hold)
            window.addGestureRecognizer(tap)
            window.addGestureRecognizer(hold)
            recognizers.append(tap)
            recognizers.append(hold)
        }
    }

    private func detachRecognizers() {
        guard let attachedWindow else { return }
        for recognizer in recognizers {
            attachedWindow.removeGestureRecognizer(recognizer)
        }
        recognizers.removeAll()
        self.attachedWindow = nil
    }

    @objc private func handleSwipe(_ pan: UIPanGestureRecognizer) {
        guard isActive, let attachedWindow, let onSwipeStep else { return }
        switch pan.state {
        case .began:
            swipe = TVSettingsSwipe()
            fallthrough
        case .changed, .ended:
            swipe.move(to: pan.translation(in: attachedWindow), step: onSwipeStep)
            if pan.state == .ended { onSwipeEnd(false) }
        case .cancelled, .failed:
            onSwipeEnd(true)
        default: break
        }
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard isActive, recognizer.state == .ended, let direction = direction(for: recognizer) else { return }
        onArrowTap(direction)
    }

    @objc private func handleHold(_ recognizer: UILongPressGestureRecognizer) {
        guard isActive, let direction = direction(for: recognizer) else { return }
        switch recognizer.state {
        case .began: onArrowHoldBegin(direction)
        case .ended, .cancelled: onArrowHoldEnd(direction, recognizer.state == .cancelled)
        default: break
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        isActive
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    private func gestureName(for direction: TVPressCaptureView.ArrowDirection) -> String {
        switch direction {
        case .left: return "silo.leftPress"
        case .right: return "silo.rightPress"
        case .up, .down: return "silo.otherPress"
        }
    }

    private func direction(for recognizer: UIGestureRecognizer) -> TVPressCaptureView.ArrowDirection? {
        switch recognizer.name {
        case "silo.leftPress": return .left
        case "silo.rightPress": return .right
        default: return nil
        }
    }

    private func pressType(for direction: TVPressCaptureView.ArrowDirection) -> UIPress.PressType {
        switch direction {
        case .left: return .leftArrow
        case .right: return .rightArrow
        case .up: return .upArrow
        case .down: return .downArrow
        }
    }
}

final class PressCaptureUIView: UIView {
    var onArrowTap: (TVPressCaptureView.ArrowDirection) -> Void = { _ in }
    var onArrowHoldBegin: (TVPressCaptureView.ArrowDirection) -> Void = { _ in }
    var onArrowHoldEnd: (TVPressCaptureView.ArrowDirection) -> Void = { _ in }
    var onTouchSurfaceContactBegan: () -> Void = {}
    var onTouchSurfaceContactEnded: () -> Void = {}
    var onTouchSurfaceContactCancelled: () -> Void = {}
    var onSelect: () -> Void = {}

    /// Threshold between "tap" and "hold". 300 ms is snappy enough that a
    /// deliberate single press never feels like it missed, but long enough
    /// that a natural press-and-release doesn't trip hold-seek.
    private static let holdThreshold: TimeInterval = 0.3

    private static func holdThreshold(for direction: TVPressCaptureView.ArrowDirection) -> TimeInterval {
        switch direction {
        case .left, .right: holdThreshold
        case .up, .down: TVVerticalPress.holdThreshold
        }
    }

    private struct Pending {
        let direction: TVPressCaptureView.ArrowDirection
        var holdTimer: DispatchWorkItem?
        var didFireHold: Bool
    }
    /// In-flight arrow presses keyed by `UIPress.PressType` so multiple
    /// simultaneous presses (rare on the Siri Remote, but possible on a
    /// Bluetooth keyboard) track independently.
    private var pending: [UIPress.PressType: Pending] = [:]
    private var activeIndirectTouchIDs: Set<ObjectIdentifier> = []
    /// Reports the contact once the finger has rested. One that ends sooner is
    /// not reported at all.
    private var contactRest: Task<Void, Never>?
    private var hasReportedContact = false

    override var canBecomeFocused: Bool { true }

    deinit {
        for entry in pending.values {
            entry.holdTimer?.cancel()
        }
        contactRest?.cancel()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window == nil else { return }
        // Cancel pending arrow holds so a removed view never fires hold-seek
        // after SwiftUI swaps it out (Up Next, item change, HUD).
        cancelAllPendingArrows()
        // SwiftUI removes this view whenever the player covers it (Up Next,
        // an item change, the HUD), so the end of a touch already in progress
        // may never reach it. End the contact here so nothing keyed to it,
        // such as the timeline preview, stays up waiting for that report.
        guard !activeIndirectTouchIDs.isEmpty else { return }
        activeIndirectTouchIDs.removeAll()
        finishContact(cancelled: true)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let indirectTouches = touches.filter { $0.type == .indirect }
        let wasInactive = activeIndirectTouchIDs.isEmpty
        activeIndirectTouchIDs.formUnion(indirectTouches.map(ObjectIdentifier.init))
        if wasInactive, !activeIndirectTouchIDs.isEmpty {
            contactRest?.cancel()
            contactRest = Task { [weak self] in
                try? await Task.sleep(for: .seconds(TVPlayerMetrics.touchRests))
                guard let self, !Task.isCancelled, !self.activeIndirectTouchIDs.isEmpty else { return }
                self.hasReportedContact = true
                self.onTouchSurfaceContactBegan()
            }
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishIndirectTouches(touches, cancelled: false)
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishIndirectTouches(touches, cancelled: true)
        super.touchesCancelled(touches, with: event)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let direction = Self.arrowDirection(from: press.type) {
                handled = true
                startArrow(type: press.type, direction: direction)
            } else if press.type == .select {
                handled = true
                onSelect()
            }
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses where Self.arrowDirection(from: press.type) != nil {
            handled = true
            endArrow(type: press.type)
        }
        if !handled {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses where Self.arrowDirection(from: press.type) != nil {
            cancelArrow(type: press.type)
        }
        super.pressesCancelled(presses, with: event)
    }

    private func startArrow(type: UIPress.PressType, direction: TVPressCaptureView.ArrowDirection) {
        // Schedule the hold-fire callback. If `pressesEnded` runs before
        // it executes, we cancel and emit a tap instead.
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, var entry = self.pending[type] else { return }
            entry.didFireHold = true
            self.pending[type] = entry
            self.onArrowHoldBegin(direction)
        }
        pending[type] = Pending(direction: direction, holdTimer: workItem, didFireHold: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdThreshold(for: direction), execute: workItem)
    }

    private func endArrow(type: UIPress.PressType) {
        guard let entry = pending.removeValue(forKey: type) else { return }
        entry.holdTimer?.cancel()
        if entry.didFireHold {
            onArrowHoldEnd(entry.direction)
        } else {
            onArrowTap(entry.direction)
        }
    }

    private func cancelArrow(type: UIPress.PressType) {
        guard let entry = pending.removeValue(forKey: type) else { return }
        entry.holdTimer?.cancel()
    }

    private func cancelAllPendingArrows() {
        for entry in pending.values {
            entry.holdTimer?.cancel()
        }
        pending.removeAll()
    }

    private func finishIndirectTouches(_ touches: Set<UITouch>, cancelled: Bool) {
        let endedIDs = Set(touches
            .filter { $0.type == .indirect }
            .map(ObjectIdentifier.init))
            .intersection(activeIndirectTouchIDs)
        guard !endedIDs.isEmpty else { return }
        activeIndirectTouchIDs.subtract(endedIDs)
        if activeIndirectTouchIDs.isEmpty { finishContact(cancelled: cancelled) }
    }

    private func finishContact(cancelled: Bool) {
        contactRest?.cancel()
        contactRest = nil
        guard hasReportedContact else { return }
        hasReportedContact = false
        if cancelled { onTouchSurfaceContactCancelled() } else { onTouchSurfaceContactEnded() }
    }

    private static func arrowDirection(from type: UIPress.PressType) -> TVPressCaptureView.ArrowDirection? {
        switch type {
        case .leftArrow:  return .left
        case .rightArrow: return .right
        case .upArrow:    return .up
        case .downArrow:  return .down
        default:          return nil
        }
    }
}
#endif
