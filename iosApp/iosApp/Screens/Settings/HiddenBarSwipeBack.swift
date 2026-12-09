#if os(iOS)
import SwiftUI
import UIKit

extension View {
    /// Keeps the system back swipe on a pushed page that hides the
    /// navigation bar and draws its own Back button. The system turns the
    /// swipe off while the bar is hidden; this turns it back on for this
    /// page only, while it is the top of its stack. Off, it changes nothing.
    func keepsBackSwipeWithHiddenBar(isEnabled: Bool = true) -> some View {
        background(HiddenBarSwipeBackInstaller(isEnabled: isEnabled).allowsHitTesting(false))
    }
}

private struct HiddenBarSwipeBackInstaller: UIViewRepresentable {
    let isEnabled: Bool

    func makeUIView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.isUserInteractionEnabled = false
        view.isEnabled = isEnabled
        return view
    }

    func updateUIView(_ view: InstallerView, context: Context) {
        view.isEnabled = isEnabled
    }

    final class InstallerView: UIView {
        /// The page as registered, kept so it is always the one removed,
        /// even after the page itself is gone.
        private var registration: (registry: HiddenBarPopGestureRegistry, page: ObjectIdentifier)?

        var isEnabled = false {
            didSet { if isEnabled != oldValue { update() } }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            update()
        }

        private func update() {
            unregister()
            guard isEnabled, window != nil, let (navigation, page) = stackedPage else { return }
            let registry = HiddenBarPopGestureRegistry.installed(on: navigation)
            registry.register(ObjectIdentifier(page))
            registration = (registry, ObjectIdentifier(page))
        }

        private func unregister() {
            guard let registration else { return }
            registration.registry.unregister(registration.page)
            self.registration = nil
        }

        /// The navigation controller and this page's controller in it.
        private var stackedPage: (UINavigationController, UIViewController)? {
            var responder: UIResponder? = self
            var child: UIViewController?
            while let current = responder {
                if let navigation = current as? UINavigationController, let child {
                    return (navigation, child)
                }
                if let controller = current as? UIViewController { child = controller }
                responder = current.next
            }
            return nil
        }
    }
}

/// One per navigation controller while any of its pages wants the swipe.
/// It stands in for the system's delegate on the back swipes, and puts the
/// system's delegates back once no page is registered.
@MainActor
private final class HiddenBarPopGestureRegistry {
    private static var key = 0

    private weak var navigation: UINavigationController?
    /// The installed stand-ins, by recognizer.
    private var proxies: [(recognizer: UIGestureRecognizer, proxy: HiddenBarPopGestureDelegate)] = []
    /// Pages that hide the bar and want the swipe.
    private var pages: Set<ObjectIdentifier> = []

    static func installed(on navigation: UINavigationController) -> HiddenBarPopGestureRegistry {
        if let existing = objc_getAssociatedObject(navigation, &key) as? HiddenBarPopGestureRegistry {
            return existing
        }
        let registry = HiddenBarPopGestureRegistry()
        registry.navigation = navigation
        objc_setAssociatedObject(navigation, &key, registry, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return registry
    }

    func register(_ page: ObjectIdentifier) {
        pages.insert(page)
        guard proxies.isEmpty, let navigation else { return }
        // The edge swipe begins only at the edge; the content swipe (iOS 26)
        // can begin anywhere, so it is turned on only from the edge.
        var recognizers: [(UIGestureRecognizer, edgeOnly: Bool)] = []
        if let edge = navigation.interactivePopGestureRecognizer {
            recognizers.append((edge, false))
        }
        if #available(iOS 26.0, *), let content = navigation.interactiveContentPopGestureRecognizer {
            recognizers.append((content, true))
        }
        for (recognizer, edgeOnly) in recognizers {
            let proxy = HiddenBarPopGestureDelegate(
                original: recognizer.delegate,
                acceptsOnlyEdgeTouches: edgeOnly
            ) { [weak self] in
                self?.topPageWantsSwipe ?? false
            }
            recognizer.delegate = proxy
            proxies.append((recognizer, proxy))
        }
    }

    func unregister(_ page: ObjectIdentifier) {
        pages.remove(page)
        guard pages.isEmpty else { return }
        for (recognizer, proxy) in proxies where recognizer.delegate === proxy {
            recognizer.delegate = proxy.original
        }
        proxies = []
    }

    /// The top page is registered and can be popped now.
    private var topPageWantsSwipe: Bool {
        guard let navigation, let top = navigation.topViewController else { return false }
        return pages.contains(ObjectIdentifier(top))
            && navigation.viewControllers.count > 1
            && navigation.transitionCoordinator == nil
    }
}

/// A back swipe's delegate while a registered page is shown. The system's
/// delegate answers everything else. While the bar is hidden it refuses
/// every touch, through a private check that runs before the public ones;
/// that check is not passed on, and while the registered page is on top
/// this delegate answers instead. The content swipe (iOS 26) then takes
/// only touches that start at the leading edge, so swipes across rows,
/// chips and sliders stay with them.
@MainActor
private final class HiddenBarPopGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    /// Read when UIKit asks which messages this delegate answers, which it
    /// does on the main thread like every other gesture call.
    nonisolated(unsafe) weak var original: UIGestureRecognizerDelegate?
    private let acceptsOnlyEdgeTouches: Bool
    private let topPageWantsSwipe: @MainActor () -> Bool
    /// Whether the touch the recognizer last received started at the edge.
    private var touchStartedAtEdge = false

    /// The width of the leading strip a content swipe may start in, like the
    /// system's edge swipe.
    private static let edgeWidth: CGFloat = 24

    init(
        original: UIGestureRecognizerDelegate?,
        acceptsOnlyEdgeTouches: Bool,
        topPageWantsSwipe: @escaping @MainActor () -> Bool
    ) {
        self.original = original
        self.acceptsOnlyEdgeTouches = acceptsOnlyEdgeTouches
        self.topPageWantsSwipe = topPageWantsSwipe
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard topPageWantsSwipe() else {
            return original?.gestureRecognizerShouldBegin?(gestureRecognizer) ?? true
        }
        return !acceptsOnlyEdgeTouches || touchStartedAtEdge
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive event: UIEvent
    ) -> Bool {
        guard topPageWantsSwipe() else {
            return original?.gestureRecognizer?(gestureRecognizer, shouldReceive: event) ?? true
        }
        guard acceptsOnlyEdgeTouches else { return true }
        guard event.type == .touches else { return false }
        return event.allTouches?.contains {
            $0.phase == .began && Self.startsAtLeadingEdge($0, of: gestureRecognizer.view)
        } ?? false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        touchStartedAtEdge = Self.startsAtLeadingEdge(touch, of: gestureRecognizer.view)
        guard topPageWantsSwipe() else {
            return original?.gestureRecognizer?(gestureRecognizer, shouldReceive: touch) ?? true
        }
        return !acceptsOnlyEdgeTouches || touchStartedAtEdge
    }

    /// Whether `touch` starts at the leading edge of the navigation
    /// controller's view, which a sidebar beside it moves in from the window's.
    private static func startsAtLeadingEdge(_ touch: UITouch, of view: UIView?) -> Bool {
        guard let view else { return false }
        let x = touch.location(in: view).x
        return view.effectiveUserInterfaceLayoutDirection == .rightToLeft
            ? x >= view.bounds.maxX - edgeWidth
            : x <= edgeWidth
    }

    /// The system's private receive checks, which hold the hidden-bar
    /// refusal; the public ones above stand in for them.
    nonisolated private static func isPrivateReceiveCheck(_ selector: Selector) -> Bool {
        let name = NSStringFromSelector(selector)
        return name.hasPrefix("_") && name.contains("shouldReceive")
    }

    // Everything else goes to the system's delegate as is.
    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        if Self.isPrivateReceiveCheck(aSelector) { return false }
        return original?.responds(to: aSelector) ?? false
    }

    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        guard !Self.isPrivateReceiveCheck(aSelector), original?.responds(to: aSelector) == true else {
            return super.forwardingTarget(for: aSelector)
        }
        return original
    }
}
#endif
