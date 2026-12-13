import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Phone rails share a top edge even when one card has more metadata.
/// Other platforms retain their existing layout and focus behavior.
enum HorizontalMediaRailLayout {
    static var isPhone: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    static var cardAlignment: VerticalAlignment {
        #if os(macOS)
        // Centre alignment shifts a card whose caption has fewer lines than
        // its neighbours, so artwork in one row sat at different heights.
        .top
        #else
        isPhone ? .top : .center
        #endif
    }
    // Track the first visible card on iOS, even when the sidebar changes
    // how many cards fit. Mac rows keep their centered selection.
    static var scrollAnchor: UnitPoint {
        #if os(iOS)
        .leading
        #else
        .center
        #endif
    }

    /// A swipe keeps its momentum and can travel several cards, then the
    /// rail settles the nearest card into place. `.always` capped every
    /// swipe at one card, which made the rails feel touchy.
    static var targetBehavior: ViewAlignedScrollTargetBehavior {
        #if os(iOS)
        // The explicit leading anchor is iOS 26+. iOS 18 keeps the system anchor.
        if #available(iOS 26.0, *) {
            return .viewAligned(limitBehavior: .never, anchor: isPhone ? .leading : nil)
        } else {
            return .viewAligned(limitBehavior: .never)
        }
        #else
        return .viewAligned(limitBehavior: .never)
        #endif
    }
}

extension View {
    /// Attach to a horizontal media rail's ScrollView, whose card stack is
    /// marked `.scrollTargetLayout()`, so every rail settles the same way.
    /// tvOS rails follow focus instead, so this is a no-op there.
    @ViewBuilder
    func mediaRailScrolling() -> some View {
        #if os(tvOS)
        self
        #else
        scrollTargetBehavior(HorizontalMediaRailLayout.targetBehavior)
        #endif
    }

    /// Attach to the stack INSIDE a horizontal ScrollView to let a mouse
    /// click-and-drag scroll it on the Mac, where a scroll view otherwise only
    /// follows a trackpad or wheel. A click still opens the item under it; a
    /// drag doesn't. Inside, so the nearest native scroll view is the rail,
    /// not its vertically scrolling page. A no-op on other platforms.
    @ViewBuilder
    func mouseDragScrolling() -> some View {
        #if os(macOS)
        background(MacMouseDragScrollingAnchor().allowsHitTesting(false))
        #else
        self
        #endif
    }

    /// Attach to the stack INSIDE a horizontal media ScrollView, so the
    /// nearest native scroll view is the rail, not its vertically scrolling page.
    @ViewBuilder
    func phoneMediaRailBounds(includePad: Bool = false) -> some View {
        #if os(iOS)
        if includePad || HorizontalMediaRailLayout.isPhone {
            background(PhoneMediaRailBounds().allowsHitTesting(false))
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct PhoneMediaRailBounds: UIViewRepresentable {
    func makeUIView(context: Context) -> PhoneMediaRailBoundsView {
        PhoneMediaRailBoundsView()
    }

    func updateUIView(_ uiView: PhoneMediaRailBoundsView, context: Context) {
        uiView.configureEnclosingRail()
        // SwiftUI can attach or update its native scroll view after this call.
        // One deferred pass handles that without polling or replacing delegates.
        DispatchQueue.main.async { [weak uiView] in
            uiView?.configureEnclosingRail()
        }
    }
}

final class PhoneMediaRailBoundsView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        configureEnclosingRail()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        configureEnclosingRail()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Reassert after a detail cover/zoom restores SwiftUI's scroll host.
        configureEnclosingRail()
    }

    func configureEnclosingRail() {
        var ancestor = superview
        while let view = ancestor {
            if let rail = view as? UIScrollView {
                // Native scrolling/deceleration stays in charge. Unlike
                // .basedOnSize, these flags also stop long rails overscrolling
                // past their first/last card and drifting vertically on a drag.
                if rail.bouncesHorizontally { rail.bouncesHorizontally = false }
                if rail.bouncesVertically { rail.bouncesVertically = false }
                if rail.alwaysBounceHorizontal { rail.alwaysBounceHorizontal = false }
                if rail.alwaysBounceVertical { rail.alwaysBounceVertical = false }
                if !rail.isDirectionalLockEnabled { rail.isDirectionalLockEnabled = true }
                return
            }
            ancestor = view.superview
        }
    }
}
#endif
