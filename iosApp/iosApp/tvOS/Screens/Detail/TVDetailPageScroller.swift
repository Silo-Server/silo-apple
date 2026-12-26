#if os(tvOS)
import SwiftUI
import UIKit

/// Keep a native focus target below the hero and episodes at all times.
/// With a cast row in place, the HD can wait to lay out the sections below
/// it until the page scrolls. Without cast the first of these rows must be
/// ready to take focus even while the episode carousel pins the page.
struct TVDetailSecondarySections<Content: View>: View {
    let hasCast: Bool
    @ViewBuilder var content: () -> Content

    var body: some View {
        if AppleDecodeCapabilities.isAppleTVHD && hasCast {
            LazyVStack(alignment: .leading, spacing: TVDetailLayout.bodySectionSpacing) {
                content()
            }
        } else {
            content()
        }
    }
}

/// Moves the movie and series pages' outer vertical scroll view when focus
/// changes region: back to the hero when the top of the page takes focus,
/// and to a centered section when a rail below it does. Every nested
/// horizontal rail stays fully native.
///
/// Pages hold it in `@State` and call it from focus callbacks. It is a plain
/// class so those calls never re-evaluate the page; a page rebuild on each
/// region change stalled the main thread and dropped frames from the scroll
/// on older Apple TVs.
///
/// A new trip starts from where the page visibly is, so a rapid reversal in
/// either direction continues smoothly instead of letting two animations race
/// to the finish. The two trips run differently because of what the focus
/// engine does next:
///
/// - Centering a section moves the offset frame by frame
///   (`TVDetailPageScrollDriver`). A quick move on to the next rail starts a
///   native reveal, which plans from the current offset and must find the
///   page where it visibly is.
/// - The return to the hero is a Core Animation trip that sets the offset to
///   the top at once. The rows at the top are then already on screen as far
///   as the engine is concerned, so fast Up presses through them start no
///   native reveals to fight the trip.
///
/// Both trips animate even with Reduce Motion on, as the focus engine's own
/// scrolling does everywhere else in the app.
final class TVDetailPageScroller {
    private(set) weak var scrollView: UIScrollView?
    private let anchors = NSMapTable<NSString, UIView>.strongToWeakObjects()
    private let descent = TVDetailPageScrollDriver()
    private var returnAnimator: UIViewPropertyAnimator?
    private var returnGeneration = 0
    /// True while focus sits in a region that keeps the page at the top with
    /// scrolling off: the series page's season row and episodes.
    private(set) var pinsTop = false

    func attach(_ scrollView: UIScrollView) {
        guard self.scrollView !== scrollView else { return }
        stopTrips()
        self.scrollView = scrollView
        if pinsTop {
            pinTopAndLock()
        }
    }

    func detach() {
        pinsTop = false
        stopTrips()
        scrollView?.isScrollEnabled = true
        scrollView = nil
    }

    /// Registers the marker view laid out behind a section; see
    /// `tvDetailScrollAnchor(_:id:)`.
    func setAnchor(_ view: UIView, for id: String) {
        anchors.setObject(view, forKey: id as NSString)
    }

    /// Brings the hero back to the top of the screen.
    ///
    /// - Parameters:
    ///   - animated: False for moves between rows that should already be
    ///     resting at the top. The page still animates when a trip is under
    ///     way, since jumping then is a snap.
    ///   - pinning: Keeps the page at the top with scrolling off once it
    ///     lands, until `unpin()` or `center(_:)`.
    func scrollToTop(animated: Bool = true, pinning: Bool = false) {
        pinsTop = pinning
        // Fast Up presses carry focus on through the top rows while the
        // return is still under way. It is already headed for the top;
        // restarting it would ease in again from a standstill on every press.
        if returnAnimator?.state == .active { return }

        let continuesInFlightTrip = descent.isRunning
        stopTrips()
        guard let scrollView else { return }

        scrollView.isScrollEnabled = true
        let target = topOffset(in: scrollView)
        guard animated || continuesInFlightTrip,
              abs(scrollView.contentOffset.y - target.y) > 0.5 else {
            scrollView.setContentOffset(target, animated: false)
            if pinning { scrollView.isScrollEnabled = false }
            return
        }
        animateReturn(to: target)
    }

    /// Centers the section anchored as `id`. A press during the return stops
    /// it where the page visibly is and descends from there.
    func center(_ id: String) {
        pinsTop = false
        stopTrips()
        guard let scrollView else { return }
        scrollView.isScrollEnabled = true
        guard let anchor = anchors.object(forKey: id as NSString) else { return }

        let target = centeredOffset(for: anchor, in: scrollView)
        guard abs(scrollView.contentOffset.y - target.y) > 0.5 else {
            scrollView.setContentOffset(target, animated: false)
            return
        }
        // A native reveal that starts during the trip (a quick move on to
        // the next rail, or along this one) takes over from wherever the
        // page is.
        descent.start(scrollView, to: target)
    }

    /// Lets native reveals move the page again. Leaves a return to the hero
    /// running: focus moving between the top rows wants the page at the top
    /// too, and stopping the return there made it pause and ease in again.
    /// The return pins the page only if `scrollToTop(pinning: true)` is the
    /// latest request when it lands.
    func unpin() {
        pinsTop = false
        descent.stop()
        scrollView?.isScrollEnabled = true
    }

    /// Eases out like the focus engine's own reveal: most of the way in
    /// about 0.3 s.
    private func animateReturn(to target: CGPoint) {
        guard let scrollView else { return }
        returnGeneration &+= 1
        let generation = returnGeneration
        let animator = UIViewPropertyAnimator(
            duration: 0.8,
            timingParameters: UICubicTimingParameters(
                controlPoint1: CGPoint(x: 0.15, y: 0.45),
                controlPoint2: CGPoint(x: 0.25, y: 1)
            )
        )
        returnAnimator = animator
        animator.addAnimations { [weak scrollView] in
            scrollView?.setContentOffset(target, animated: false)
        }
        animator.addCompletion { [weak self, weak scrollView] _ in
            guard let self, self.returnGeneration == generation else { return }
            self.returnAnimator = nil
            guard self.pinsTop, let scrollView else { return }
            scrollView.setContentOffset(self.topOffset(in: scrollView), animated: false)
            scrollView.isScrollEnabled = false
        }
        animator.startAnimation()
    }

    /// Stops either trip where the page visibly is.
    private func stopTrips() {
        descent.stop()
        returnGeneration &+= 1
        guard let returnAnimator else { return }
        self.returnAnimator = nil
        if returnAnimator.state == .active {
            returnAnimator.stopAnimation(false)
            returnAnimator.finishAnimation(at: .current)
        } else {
            returnAnimator.stopAnimation(true)
        }
    }

    private func pinTopAndLock() {
        guard let scrollView else { return }
        scrollView.setContentOffset(topOffset(in: scrollView), animated: false)
        scrollView.isScrollEnabled = false
    }

    private func topOffset(in scrollView: UIScrollView) -> CGPoint {
        CGPoint(
            x: scrollView.contentOffset.x,
            y: -scrollView.adjustedContentInset.top
        )
    }

    /// Equivalent of `scrollTo(id, anchor: .center)` for the anchor view,
    /// clamped to the scrollable range like the SwiftUI proxy does.
    private func centeredOffset(for anchor: UIView, in scrollView: UIScrollView) -> CGPoint {
        let rect = scrollView.convert(anchor.bounds, from: anchor)
        let viewportHeight = scrollView.bounds.height
        let minY = -scrollView.adjustedContentInset.top
        let maxY = max(
            minY,
            scrollView.contentSize.height
                + scrollView.adjustedContentInset.bottom
                - viewportHeight
        )
        let centered = rect.midY - viewportHeight / 2
        return CGPoint(
            x: scrollView.contentOffset.x,
            y: min(max(centered, minY), maxY)
        )
    }
}

/// Runs a centering trip by moving the page's scroll view a little every
/// frame, the way the focus engine's own reveal does, so its offset is always
/// where the page visibly is. A Core Animation trip set the end offset at
/// once: a quick Down on to the next rail then planned its native reveal from
/// that end point and left the rail focused below the screen.
private final class TVDetailPageScrollDriver: NSObject {
    /// Share of the remaining distance covered per unit time, close to the
    /// focus engine's reveal as measured on an Apple TV 4K: most of the way
    /// in about 0.3 s, settled by about 1 s.
    private static let timeConstant: CFTimeInterval = 0.15
    /// Eases the first frames in, as the engine's reveal does.
    private static let rampDuration: CFTimeInterval = 0.1
    /// Longest time one frame may advance. A main-thread stall slows the trip
    /// instead of making it jump.
    private static let maxFrameStep: CFTimeInterval = 1.0 / 30

    private weak var scrollView: UIScrollView?
    private var link: CADisplayLink?
    private var target: CGFloat = 0
    private var lastWritten: CGFloat = 0
    private var elapsed: CFTimeInterval = 0
    private var previousTimestamp: CFTimeInterval?
    /// The item focused when the trip started.
    private weak var startingFocusItem: AnyObject?

    var isRunning: Bool { link != nil }

    /// The trip ends quietly when focus moves or anything else moves the
    /// scroll view. The focus engine starts a reveal as focus moves, and one
    /// more write here would cancel it.
    func start(_ scrollView: UIScrollView, to target: CGPoint) {
        stop()
        // Writing the current offset cancels a native reveal the same focus
        // move started, so only this trip moves the page.
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        self.scrollView = scrollView
        self.target = target.y
        lastWritten = scrollView.contentOffset.y
        elapsed = 0
        previousTimestamp = nil
        startingFocusItem = UIFocusSystem.focusSystem(for: scrollView)?.focusedItem
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        guard let scrollView,
              abs(scrollView.contentOffset.y - lastWritten) <= 0.5,
              UIFocusSystem.focusSystem(for: scrollView)?.focusedItem === startingFocusItem else {
            stop()
            return
        }
        let current = scrollView.contentOffset.y
        let frameStep = link.timestamp - (previousTimestamp ?? link.timestamp - link.duration)
        let dt = min(frameStep, Self.maxFrameStep)
        previousTimestamp = link.timestamp
        elapsed += dt

        // The scroll view rounds offsets to whole pixels, so a sub-pixel step
        // never arrives. Move at least a pixel a frame, like the engine's
        // tail, and land within a pixel.
        let remaining = target - current
        let pixel = 1 / max(scrollView.traitCollection.displayScale, 1)
        guard abs(remaining) > pixel else {
            write(target, to: scrollView)
            stop()
            return
        }
        let ramp = min(1, elapsed / Self.rampDuration)
        let fraction = (1 - exp(-dt / Self.timeConstant)) * ramp
        let step = max(abs(remaining) * CGFloat(fraction), pixel)
        write(current + (remaining > 0 ? step : -step), to: scrollView)
    }

    private func write(_ y: CGFloat, to scrollView: UIScrollView) {
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: y),
            animated: false
        )
        lastWritten = scrollView.contentOffset.y
    }
}

extension View {
    /// Connects a detail page's vertical scroll view to `scroller`. Apply to
    /// the scroll view's content.
    func tvDetailPageScroller(_ scroller: TVDetailPageScroller) -> some View {
        background {
            TVDetailScrollViewResolver { scroller.attach($0) }
        }
    }

    /// Marks this section as the one `scroller.center(id)` centers, while
    /// `active` holds.
    func tvDetailScrollAnchor(
        _ scroller: TVDetailPageScroller,
        id: String,
        when active: Bool = true
    ) -> some View {
        background {
            if active {
                TVDetailScrollAnchor { scroller.setAnchor($0, for: id) }
            }
        }
    }
}

/// Invisible marker laid out behind a page section. Its UIView frame is what
/// the scroller converts into scroll content space to center that section
/// without going through the SwiftUI scroll proxy.
private struct TVDetailScrollAnchor: UIViewRepresentable {
    let onResolve: (UIView) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        onResolve(view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        onResolve(uiView)
    }
}
#endif
